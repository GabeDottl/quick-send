// Durable storage for every message: each one gets a folder that outlives crashes, failed
// transcription and failed sends, so nothing typed or spoken is lost.
//   <dataFolder>/recordings/<yyyy-MM-dd_HH-mm-ss>/
//     audio.wav   16 kHz mono 16-bit, appended while recording and flushed every second
//     shot-N.png  screenshots taken while composing
//     meta.json   status, transcript, target and the last error
import Foundation

enum Kind: String { case text, voice }

struct LocalClip: Codable, Equatable {
  let filename: String
  let estimateSeconds: Int
  var compressionFinished = false

  init(filename: String, bytes: Int64) {
    self.filename = filename
    // The 170 MB game capture took 19 s. Round up from a conservative 8 MB/s.
    estimateSeconds = max(5, Int(ceil(Double(bytes) / 40_000_000)) * 5)
  }

  func note(in folder: URL) -> String {
    let path = folder.appendingPathComponent(filename).path
    let location = "Screen recording on this Mac: `\(path)`. The local copy is kept for 30 days."
    guard !compressionFinished else { return location }
    return location + " The original is readable now. Quick Send prepares a smaller copy at the same path (roughly \(estimateSeconds) seconds from the end of capture)."
  }
}

struct Meta: Codable, Equatable {
  enum Status: String, Codable {
    case recording, recorded, transcribed, sent, failed, cancelled
  }
  enum Step: String, Codable { case transcribe, send }

  var createdAt: Date
  var status: Status
  /// "voice" or "text": decides the target when one was never resolved.
  var kind: String
  var failedStep: Step?
  var error: String?
  var transcript: String?
  var target: String?
  var targetTitle: String?
  var targetError: String?
  var desktopReceipt: String?
  var desktopMessageID: String?

  var desktopDeliveryPending: Bool { desktopReceipt == "queued" || desktopReceipt == "accepted" }
  var dispatchKey: String?
  var images: [String] = []
  var localClip: LocalClip?
  /// Seconds of audio, set when recording stops or is recovered.
  var duration: Double?
  var sentAt: Date?
  /// Found still recording at launch, so the app died mid-recording.
  var recovered = false
  /// The engine that produced the transcript, and whether it stood in for the chosen one.
  var engine: String?
  var model: String?
  var fallback: Bool?

  /// "Deepgram nova-3", "Apple (fallback)": which engine wrote the transcript, if known.
  var engineLabel: String? {
    guard let engine else { return nil }
    let name = [engine.capitalized, model].compactMap { $0 }.joined(separator: " ")
    return fallback == true ? "\(name) (fallback)" : name
  }
}

struct Recording {
  let folder: URL
  var meta: Meta

  var id: String { folder.lastPathComponent }
  var audio: URL { folder.appendingPathComponent("audio.wav") }
  var hasAudio: Bool { FileManager.default.fileExists(atPath: audio.path) }
  var imageFiles: [URL] { meta.images.map { folder.appendingPathComponent($0) } }

  /// What a retry would do next, or nil when there is nothing to retry.
  var retryStep: Meta.Step? {
    switch meta.status {
    case .recording: return nil
    case .sent: return !meta.desktopDeliveryPending && meta.fallback == true && hasAudio ? .transcribe : nil
    case .transcribed: return .send
    case .recorded, .cancelled: return meta.transcript == nil && hasAudio ? .transcribe : .send
    case .failed: return meta.failedStep ?? .send
    }
  }

  func save() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(meta).write(
      to: folder.appendingPathComponent("meta.json"), options: .atomic)
  }
}

enum Store {
  static var root = Config.current.dataURL.appendingPathComponent("recordings")
  static let retention: TimeInterval = 30 * 24 * 3600
  /// Screen recordings are large, so they go sooner. T3 keeps its own copy of what was sent.
  static let clipRetention: TimeInterval = 3 * 24 * 3600

  private static let folderName: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return formatter
  }()

  static func create(status: Meta.Status, kind: Kind, at date: Date = Date()) throws -> Recording {
    var name = folderName.string(from: date)
    var folder = root.appendingPathComponent(name)
    var suffix = 1
    while FileManager.default.fileExists(atPath: folder.path) {
      suffix += 1
      name = "\(folderName.string(from: date))-\(suffix)"
      folder = root.appendingPathComponent(name)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let recording = Recording(
      folder: folder, meta: Meta(createdAt: date, status: status, kind: kind.rawValue))
    try recording.save()
    return recording
  }

  static func load(_ folder: URL) -> Recording? {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")) else {
      return nil
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let meta = try? decoder.decode(Meta.self, from: data) else { return nil }
    return Recording(folder: folder, meta: meta)
  }

  /// Newest first.
  static func all() -> [Recording] {
    let folders =
      (try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    // meta.json keeps whole seconds, so folder names (suffixed in creation order) break ties.
    return folders.compactMap(load).sorted {
      ($0.meta.createdAt, $0.id.count, $0.id) > ($1.meta.createdAt, $1.id.count, $1.id)
    }
  }

  /// Run at launch: anything still marked recording was cut off by a crash or kill.
  @discardableResult
  static func recoverInterrupted(except active: URL? = nil) -> [Recording] {
    all().filter { $0.meta.status == .recording && $0.folder != active }.compactMap { found in
      var recording = found
      if recording.hasAudio { recording.meta.duration = WAVWriter.repairHeader(recording.audio) }
      recording.meta.status = .recorded
      recording.meta.recovered = true
      try? recording.save()
      Events.add(recording.folder, "recovered", [
        "reason": "the app stopped while recording (crash, kill or reinstall)",
        "seconds": recording.meta.duration ?? 0,
      ])
      return recording
    }
  }

  static func purge(olderThan age: TimeInterval = retention, now: Date = Date()) {
    for var recording in all() {
      let elapsed = now.timeIntervalSince(recording.meta.createdAt)
      if elapsed > age {
        try? FileManager.default.removeItem(at: recording.folder)
      } else if elapsed > clipRetention {
        // A path shared in a T3 message has no server copy. Keep it with the dictation.
        let expired = recording.meta.images.filter {
          $0.hasSuffix(".mov") && $0 != recording.meta.localClip?.filename
        }
        guard !expired.isEmpty else { continue }
        for clip in expired {
          try? FileManager.default.removeItem(at: recording.folder.appendingPathComponent(clip))
        }
        recording.meta.images.removeAll { expired.contains($0) }
        try? recording.save()
      }
    }
  }
}

/// A WAV file that is valid on disk at every moment: the header's sizes are patched on close,
/// and `repairHeader` rebuilds them from the file length after a crash.
final class WAVWriter {
  static let sampleRate = 16_000
  private let handle: FileHandle
  private var lastSync = Date()
  private let lock = NSLock()
  private var written = 0

  /// Samples written so far; read from the main thread while the audio thread appends.
  var position: Int {
    lock.lock()
    defer { lock.unlock() }
    return written
  }

  init(_ url: URL) throws {
    FileManager.default.createFile(atPath: url.path, contents: WAVWriter.header(dataBytes: 0))
    handle = try FileHandle(forWritingTo: url)
    handle.seekToEndOfFile()
  }

  func append(_ samples: UnsafeBufferPointer<Int16>) {
    handle.write(Data(buffer: samples))
    lock.lock()
    written += samples.count
    lock.unlock()
    if Date().timeIntervalSince(lastSync) >= 1 {
      try? handle.synchronize()
      lastSync = Date()
    }
  }

  /// Finishes the header and returns the recording's length in seconds.
  @discardableResult
  func close() -> Double {
    let dataBytes = UInt32(max(0, Int(handle.offsetInFile) - 44))
    handle.seek(toFileOffset: 0)
    handle.write(WAVWriter.header(dataBytes: dataBytes))
    try? handle.synchronize()
    try? handle.close()
    return WAVWriter.seconds(dataBytes)
  }

  /// Copies samples `from..<to` of a finished WAV into a WAV of its own: an audio clip cut
  /// from the one recording, so nothing is recorded twice.
  static func cut(_ source: URL, from: Int, to: Int, into file: URL) throws {
    let audio = try Data(contentsOf: source)
    let start = min(44 + from * 2, audio.count)
    let end = min(44 + to * 2, audio.count)
    guard end > start else { throw Failure("the audio clip is empty") }
    try (header(dataBytes: UInt32(end - start)) + audio[start..<end]).write(to: file)
  }

  static func seconds(_ dataBytes: UInt32) -> Double { Double(dataBytes) / Double(sampleRate * 2) }

  /// Rebuilds the sizes from the file length; returns the recording's length in seconds.
  @discardableResult
  static func repairHeader(_ url: URL) -> Double? {
    guard let handle = try? FileHandle(forUpdating: url) else { return nil }
    let length = handle.seekToEndOfFile()
    // Drop a torn trailing byte so the data stays whole 16-bit samples.
    let dataBytes = UInt32(max(0, Int(length) - 44) & ~1)
    handle.seek(toFileOffset: 0)
    handle.write(header(dataBytes: dataBytes))
    try? handle.close()
    return seconds(dataBytes)
  }

  static func header(dataBytes: UInt32) -> Data {
    var data = Data()
    func put(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
    func put32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    func put16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    put("RIFF")
    put32(36 + dataBytes)
    put("WAVE")
    put("fmt ")
    put32(16)
    put16(1)  // PCM
    put16(1)  // mono
    put32(UInt32(sampleRate))
    put32(UInt32(sampleRate * 2))
    put16(2)
    put16(16)
    put("data")
    put32(dataBytes)
    return data
  }
}
