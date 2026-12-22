// Talks to the running T3 Code server the way its web client does: one WebSocket RPC call per
// request (orchestration.dispatchCommand, attachments.createUploadUrl) plus a signed upload POST.
import Foundation

struct Failure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

func log(_ message: String) {
  FileHandle.standardError.write("\(Date()) \(message)\n".data(using: .utf8)!)
}

/// Runs a command to completion; returns trimmed stdout, or throws with its output on failure.
@discardableResult
func run(_ path: String, _ arguments: [String], stdin: String? = nil) throws -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: path)
  process.arguments = arguments
  let input = Pipe(), output = Pipe(), errors = Pipe()
  process.standardInput = input
  process.standardOutput = output
  process.standardError = errors
  try process.run()
  if let stdin { input.fileHandleForWriting.write(stdin.data(using: .utf8)!) }
  try? input.fileHandleForWriting.close()
  let out = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
  let err = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
  process.waitUntilExit()
  let name = URL(fileURLWithPath: path).lastPathComponent
  guard process.terminationStatus == 0 else {
    let detail = (err + out).trimmingCharacters(in: .whitespacesAndNewlines)
    throw Failure("\(name) exited \(process.terminationStatus): \(detail)")
  }
  return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

enum T3 {
  static var origin: String { Config.current.t3Origin }

  // Alternate endpoints can be SSH tunnels even when their hostname is loopback.
  static var usesLocalServer: Bool { origin == Config().t3Origin }

  static let maxFileBytes = 50 * 1024 * 1024
  static let cli = "\(NSHomeDirectory())/.local/bin/t3"
  static var database: String { expand(Config.current.t3Database).path }
  static let tokenFile = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("T3 Quick Send/token")

  struct Image {
    let file: URL
    let mimeType: String
  }

  /// Uploads the images and clips, then sends one message carrying the text and all of them.
  /// `events` is the recording folder whose trail gets each upload and the dispatch.
  static func send(_ text: String, images: [Image] = [], to threadId: String, events: URL? = nil)
    throws
  {
    try withAuthRetry {
      var attachments: [[String: Any]] = []
      for image in images {
        let data = try Data(contentsOf: image.file)
        let name = image.file.lastPathComponent
        // Video clips go as files: the agent gets a path, as with any other file.
        let type = image.mimeType.hasPrefix("image/") ? "image" : "file"
        let started = Date()
        let upload = try rpc(
          "attachments.createUploadUrl",
          ["type": type, "name": name, "mimeType": image.mimeType, "sizeBytes": data.count])
        guard let id = upload["attachmentId"] as? String, let path = upload["relativeUrl"] as? String
        else { throw Failure("upload URL missing from T3's reply") }
        try post(data, to: URL(string: origin + path)!, mimeType: image.mimeType)
        Events.add(events, "upload", [
          "file": name, "type": type, "mimeType": image.mimeType, "bytes": data.count,
          "ms": Events.ms(since: started),
        ])
        attachments.append([
          "type": type, "id": id, "name": name, "mimeType": image.mimeType,
          "sizeBytes": data.count,
        ])
      }
      let id = UUID().uuidString.lowercased()
      let started = Date()
      _ = try rpc(
        "orchestration.dispatchCommand",
        [
          "type": "message.dispatch", "commandId": id, "messageId": id, "threadId": threadId,
          "text": text, "attachments": attachments, "createdBy": "user", "creationSource": "web",
          "dispatchMode": ["type": "queue_after_active"],
        ])
      Events.add(events, "dispatch", [
        "thread": threadId, "chars": text.count, "attachments": attachments.count,
        "ms": Events.ms(since: started),
      ])
    }
  }

  /// The thread most recently open in a focused T3 window: T3 stamps lastVisitedAt on each view.
  /// Read-only, because this is T3's live database.
  static func lastVisitedThread() throws -> String {
    let id = try run(
      "/usr/bin/sqlite3",
      [
        "file:\(database)?mode=ro",
        """
        select thread_id from orchestration_v2_projection_threads
        where archived_at is null and deleted_at is null
          and json_extract(payload_json, '$.lastVisitedAt') is not null
          -- Creating a thread stamps a visit at its creation time; only later visits are real.
          and julianday(json_extract(payload_json, '$.lastVisitedAt')) > julianday(created_at) + 2.0 / 86400
        order by json_extract(payload_json, '$.lastVisitedAt') desc limit 1
        """,
      ])
    guard !id.isEmpty else { throw Failure("no visited T3 thread found") }
    return id
  }

  /// Threads viewed most recently, for "Send to".
  static func recentThreads(limit: Int = 8) throws -> [(id: String, title: String)] {
    let rows = try run(
      "/usr/bin/sqlite3",
      [
        "-separator", "\t", "file:\(database)?mode=ro",
        """
        select thread_id, title from orchestration_v2_projection_threads
        where archived_at is null and deleted_at is null
          and julianday(json_extract(payload_json, '$.lastVisitedAt')) > julianday(created_at) + 2.0 / 86400
        order by json_extract(payload_json, '$.lastVisitedAt') desc limit \(limit)
        """,
      ])
    return rows.split(separator: "\n").compactMap { line in
      let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
      return fields.count == 2 ? (fields[0], fields[1]) : nil
    }
  }

  /// The thread's title for confirmations, or nil when it cannot be read.
  static func title(of threadId: String) -> String? {
    let quoted = threadId.replacingOccurrences(of: "'", with: "''")
    let title = try? run(
      "/usr/bin/sqlite3",
      [
        "file:\(database)?mode=ro",
        "select title from orchestration_v2_projection_threads where thread_id = '\(quoted)'",
      ])
    return title?.isEmpty == false ? title : nil
  }

  // MARK: Auth

  struct Unauthorized: Error {}

  /// A long-lived environment session minted once with the t3 CLI and kept at 0600.
  static func token(fresh: Bool = false) throws -> String {
    if !fresh, let saved = try? String(contentsOf: tokenFile, encoding: .utf8), !saved.isEmpty {
      return saved.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let issued = try run(
      cli,
      [
        "auth", "session", "issue", "--scope", "orchestration:read", "--scope",
        "orchestration:operate", "--ttl", "3650d", "--label", "T3 Quick Send", "--token-only",
      ])
    try FileManager.default.createDirectory(
      at: tokenFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(
      atPath: tokenFile.path, contents: Data(issued.utf8), attributes: [.posixPermissions: 0o600])
    log("issued a new T3 session token")
    return issued
  }

  private static func withAuthRetry(_ body: () throws -> Void) throws {
    do { try body() } catch is Unauthorized {
      log("T3 answered 401; issuing a new token and trying once more")
      _ = try token(fresh: true)
      try body()
    }
  }

  // MARK: Transport

  private static func post(_ data: Data, to url: URL, mimeType: String) throws {
    var request = URLRequest(url: url, timeoutInterval: 60)
    request.httpMethod = "POST"
    request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
    request.httpBody = data
    let (body, response) = try blocking { try await URLSession.shared.data(for: request) }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      throw Failure("upload failed (HTTP \(status)): \(String(data: body, encoding: .utf8) ?? "")")
    }
  }

  /// One request over a fresh socket; returns the Success value or throws the server's failure.
  private static func rpc(_ method: String, _ payload: [String: Any]) throws -> [String: Any] {
    var components = URLComponents(string: origin)!
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    components.path = "/ws"
    components.queryItems = [URLQueryItem(name: "orchestrationProtocol", value: "2")]
    var request = URLRequest(url: components.url!, timeoutInterval: 30)
    request.setValue("Bearer \(try token())", forHTTPHeaderField: "Authorization")
    let socket = URLSession.shared.webSocketTask(with: request)
    socket.resume()
    defer { socket.cancel(with: .normalClosure, reason: nil) }

    let frame: [String: Any] = [
      "_tag": "Request", "id": "1", "tag": method, "payload": payload, "headers": [],
    ]
    let text = String(data: try JSONSerialization.data(withJSONObject: frame), encoding: .utf8)!
    do {
      try blocking { try await socket.send(.string(text)) }
    } catch {
      if (socket.response as? HTTPURLResponse)?.statusCode == 401 { throw Unauthorized() }
      throw Failure("could not reach T3 at \(origin): \(error.localizedDescription)")
    }
    let deadline = Date().addingTimeInterval(60)
    while Date() < deadline {
      let message: URLSessionWebSocketTask.Message
      do {
        message = try blocking { try await socket.receive() }
      } catch {
        if (socket.response as? HTTPURLResponse)?.statusCode == 401 { throw Unauthorized() }
        throw Failure("T3 closed the connection: \(error.localizedDescription)")
      }
      guard case .string(let raw) = message else { continue }
      // A socket frame can carry several newline-free JSON messages or an array of them.
      let parsed = try JSONSerialization.jsonObject(with: Data(raw.utf8))
      for case let item as [String: Any] in (parsed as? [Any]) ?? [parsed] {
        switch item["_tag"] as? String {
        case "Ping":
          try blocking { try await socket.send(.string(#"{"_tag":"Pong"}"#)) }
        case "Exit":
          let exit = item["exit"] as? [String: Any] ?? [:]
          if exit["_tag"] as? String == "Success" { return exit["value"] as? [String: Any] ?? [:] }
          throw Failure("T3 refused \(method): \(describe(exit["cause"]))")
        case "Defect", "ClientProtocolError":
          throw Failure("T3 protocol error: \(describe(item))")
        default:
          continue
        }
      }
    }
    throw Failure("T3 did not answer \(method) within 60s")
  }

  private static func describe(_ value: Any?) -> String {
    guard let value, JSONSerialization.isValidJSONObject(value),
      let data = try? JSONSerialization.data(withJSONObject: value)
    else { return String(describing: value) }
    return String(data: data, encoding: .utf8)!.prefix(400).description
  }
}

/// Bridges async URLSession calls into this app's plain background threads.
func blocking<T>(_ body: @escaping () async throws -> T) throws -> T {
  let semaphore = DispatchSemaphore(value: 0)
  var result: Result<T, Error>!
  Task.detached {
    do { result = .success(try await body()) } catch { result = .failure(error) }
    semaphore.signal()
  }
  semaphore.wait()
  return try result.get()
}
