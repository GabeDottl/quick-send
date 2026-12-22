import Foundation

/// Settings from `~/Library/Application Support/T3 Quick Send/config.json`. Every key is
/// optional; a missing key takes the default below. See config.example.json and the README.
/// Secrets never live here: the Deepgram key comes from the environment or `deepgramKeyFile`.
struct Config: Codable {
  /// "last" (the thread last viewed in T3) or a thread id, per hotkey.
  var textTarget = "last"
  var voiceTarget = "last"
  var messageAgent = "~/.local/bin/message-agent"
  /// "deepgram", "apple" or "command".
  var speechEngine = "deepgram"
  var deepgramModel = "nova-3"
  /// A file holding the key alone, or an env file with a DEEPGRAM_API_KEY= line.
  var deepgramKeyFile = "~/Library/Application Support/T3 Quick Send/deepgram-api-key"
  /// For "command": an executable given the audio path, printing {"value": "<transcript>"}.
  var speechCommand: String?
  var appleSpeechHelper =
    "/Applications/T3 Code (Beta).app/Contents/Resources/apple-speech/t3-apple-speech"
  var t3Origin = "http://127.0.0.1:3773"
  var t3Database = "~/.t3/userdata/statev2.sqlite"
  /// Recordings, the merged dictionary and your own dictionary entries live here.
  var dataFolder = "~/Library/Application Support/T3 Quick Send"
  /// "crosshair" (default): macOS's own `screencapture -i` selection. "freeze": snapshot the
  /// display first and select on the still picture (experimental).
  var screenshotMode = "crosshair"
  /// Screen recordings are re-encoded at 1280 wide and about this many bits per second.
  var clipBitrate = 2_000_000
  /// Read Monologue's dictionary (read-only) into the shared vocabulary.
  var monologueSync = true
  /// Used by install.sh for the app bundle and LaunchAgent, and for notification names.
  var bundleId = "com.example.t3-quick-send"

  init() {}

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = Config()
    textTarget = try c.decodeIfPresent(String.self, forKey: .textTarget) ?? d.textTarget
    voiceTarget = try c.decodeIfPresent(String.self, forKey: .voiceTarget) ?? d.voiceTarget
    messageAgent = try c.decodeIfPresent(String.self, forKey: .messageAgent) ?? d.messageAgent
    speechEngine = try c.decodeIfPresent(String.self, forKey: .speechEngine) ?? d.speechEngine
    deepgramModel = try c.decodeIfPresent(String.self, forKey: .deepgramModel) ?? d.deepgramModel
    deepgramKeyFile = try c.decodeIfPresent(String.self, forKey: .deepgramKeyFile) ?? d.deepgramKeyFile
    speechCommand = try c.decodeIfPresent(String.self, forKey: .speechCommand)
    appleSpeechHelper =
      try c.decodeIfPresent(String.self, forKey: .appleSpeechHelper) ?? d.appleSpeechHelper
    t3Origin = try c.decodeIfPresent(String.self, forKey: .t3Origin) ?? d.t3Origin
    t3Database = try c.decodeIfPresent(String.self, forKey: .t3Database) ?? d.t3Database
    dataFolder = try c.decodeIfPresent(String.self, forKey: .dataFolder) ?? d.dataFolder
    monologueSync = try c.decodeIfPresent(Bool.self, forKey: .monologueSync) ?? d.monologueSync
    screenshotMode = try c.decodeIfPresent(String.self, forKey: .screenshotMode) ?? d.screenshotMode
    clipBitrate = try c.decodeIfPresent(Int.self, forKey: .clipBitrate) ?? d.clipBitrate
    bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId) ?? d.bundleId
  }

  static var file = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/T3 Quick Send/config.json")

  static var current: Config = {
    guard let data = try? Data(contentsOf: file) else { return Config() }
    do {
      return try JSONDecoder().decode(Config.self, from: data)
    } catch {
      log("config.json is invalid, using defaults: \(error.localizedDescription)")
      return Config()
    }
  }()

  /// Writes the current settings back, for choices made in the app (the engine picker).
  static func save() {
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder.pretty.encode(current).write(to: file, options: .atomic)
  }

  var dataURL: URL { expand(dataFolder) }

  /// Prefix for the distributed notifications other apps (a usage bar) post to this one.
  static var notificationPrefix: String { Bundle.main.bundleIdentifier ?? current.bundleId }
}

/// A path from config, with a leading ~ expanded.
func expand(_ path: String) -> URL {
  URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
}
