// Debug data that ships by default: a timestamped event trail per recording (events.jsonl in its
// folder), a rotating app log, and crash reports from the previous run summarised at launch.
// Events carry counts, sizes, codes and full error text; never transcripts or keys.
import AppKit

enum Events {
  /// The git commit `install.sh` stamped into Info.plist; "dev" for other builds.
  static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"

  private static let stamp: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  private static let lock = NSLock()

  /// Appends one event to the recording's trail (when there is a folder) and to the app log.
  static func add(_ folder: URL?, _ name: String, _ fields: [String: Any] = [:]) {
    var entry: [String: Any] = ["t": stamp.string(from: Date()), "build": build, "event": name]
    entry.merge(fields.mapValues(plain)) { _, new in new }
    let summary = fields.keys.sorted().map { "\($0)=\(plain(fields[$0]!))" }.joined(separator: " ")
    log("[\(folder?.lastPathComponent ?? "app")] \(name)\(summary.isEmpty ? "" : " " + summary)")
    guard let folder,
      var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
    else { return }
    line.append(0x0A)
    lock.lock()
    defer { lock.unlock() }
    let file = folder.appendingPathComponent("events.jsonl")
    if let handle = try? FileHandle(forWritingTo: file) {
      handle.seekToEndOfFile()
      handle.write(line)
      try? handle.close()
    } else {
      try? line.write(to: file)
    }
  }

  /// JSON-safe values: numbers, strings and bools pass; anything else becomes its description.
  private static func plain(_ value: Any) -> Any {
    switch value {
    case let value as Double: return (value * 1000).rounded() / 1000
    case is Int, is Bool, is String: return value
    case let value as [String]: return value
    default: return "\(value)"
    }
  }

  /// Milliseconds since `start`, for latencies.
  static func ms(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

  static func bytes(_ file: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
  }

  /// What to paste to an agent: where the recording is, its meta and its event trail.
  static func debugInfo(_ recording: Recording) -> String {
    let read = { (name: String) in
      (try? String(contentsOf: recording.folder.appendingPathComponent(name), encoding: .utf8))
        ?? "(none)"
    }
    let files = (try? FileManager.default.contentsOfDirectory(atPath: recording.folder.path)) ?? []
    let sizes = files.sorted().map { "\($0) \(bytes(recording.folder.appendingPathComponent($0)))" }
    return """
      T3 Quick Send debug info (build \(build), copied \(stamp.string(from: Date())))
      Folder: \(recording.folder.path)
      Files: \(sizes.joined(separator: ", "))
      App log: \(Log.file.path)

      meta.json:
      ```json
      \(read("meta.json"))
      ```

      events.jsonl:
      ```
      \(read("events.jsonl").trimmingCharacters(in: .whitespacesAndNewlines))
      ```
      """
  }
}

enum Log {
  static let file = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/t3-quick-send.log")
  static let limit = 5_000_000

  /// Run at launch: rotate a large log (one previous file kept), record uncaught exceptions,
  /// and summarise a crash report macOS wrote since the last launch.
  static func start() {
    if Events.bytes(file) > limit {
      let previous = file.appendingPathExtension("1")
      try? FileManager.default.removeItem(at: previous)
      try? FileManager.default.moveItem(at: file, to: previous)
      // launchd opened stderr on the old file; point it at the new one.
      freopen(file.path, "a", stderr)
    }
    NSSetUncaughtExceptionHandler { exception in
      log("uncaught exception \(exception.name.rawValue): \(exception.reason ?? "")\n"
        + exception.callStackSymbols.prefix(20).joined(separator: "\n"))
    }
    log("started build \(Events.build), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
  }

  /// The newest crash report of this app newer than `since`, in a few lines: exception, the
  /// runtime's message, and the top frames.
  /// Reports already summarised this run, so each crash is told once.
  static var reported: Set<String> = []

  static func crashSince(_ since: Date, skipping: Set<String> = []) -> (file: String, summary: String)? {
    let folder = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/DiagnosticReports")
    let reports = ((try? FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
      .filter {
        $0.lastPathComponent.hasPrefix("t3-quick-send") && $0.pathExtension == "ips"
          && !skipping.contains($0.lastPathComponent)
      }
      .compactMap { url -> (URL, Date)? in
        guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
          .contentModificationDate, date > since else { return nil }
        return (url, date)
      }
      .sorted { $0.1 > $1.1 }
    guard let report = reports.first?.0 else { return nil }
    reported.insert(report.lastPathComponent)
    return (report.lastPathComponent, summary(of: report))
  }

  static func summary(of report: URL) -> String {
    guard let text = try? String(contentsOf: report, encoding: .utf8),
      let newline = text.firstIndex(of: "\n"),
      let body = try? JSONSerialization.jsonObject(with: Data(text[newline...].utf8)) as? [String: Any]
    else { return "crash report \(report.lastPathComponent) (unreadable)" }
    let exception = body["exception"] as? [String: Any]
    let messages = (body["asi"] as? [String: [String]])?.values.flatMap { $0 } ?? []
    let images = body["usedImages"] as? [[String: Any]] ?? []
    let threads = body["threads"] as? [[String: Any]] ?? []
    let faulting = body["faultingThread"] as? Int ?? 0
    let frames = (threads.indices.contains(faulting) ? threads[faulting]["frames"] as? [[String: Any]] : nil) ?? []
    let top = frames.prefix(16).map { frame -> String in
      let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil }
      return "  \(image ?? "?") \(frame["symbol"] as? String ?? "?")"
    }
    return ([
      "crash report \(report.lastPathComponent): \(exception?["type"] ?? "?") \(exception?["signal"] ?? "")",
      messages.isEmpty ? nil : "  message: \(messages.joined(separator: "; "))",
    ].compactMap { $0} + top).joined(separator: "\n")
  }
}
