import Foundation

/// Speech to text. `speechEngine` picks the engine: "deepgram" (default), "apple" (T3's bundled
/// helper), or "command": `speechCommand <audio path>` printing `{"value": "..."}`. When the chosen
/// engine fails, Apple Speech runs instead and the result is marked as a fallback.
enum Speech {
  static let engines = ["deepgram", "apple", "command"]

  /// Read on every call, so the key never sits in config, logs or command arguments.
  static var keySource: URL { expand(Config.current.deepgramKeyFile) }

  static var selected: String {
    get { Config.current.speechEngine }
    set {
      Config.current.speechEngine = newValue
      Config.save()
    }
  }

  struct Result {
    let text: String
    let engine: String
    var model: String? = nil
    let fallback: Bool
  }

  static var deepgramModel: String { Config.current.deepgramModel }

  /// `events` is the recording folder whose trail gets the engine calls; nil logs only.
  static func transcribe(_ file: URL, engine: String? = nil, events: URL? = nil) throws -> Result {
    let chosen = engine ?? selected
    let vocabulary = Vocabulary.current()
    let keyterms = chosen == "deepgram" ? Vocabulary.keyterms(vocabulary) : []
    Events.add(events, "dictionary", [
      "entries": vocabulary.count, "replacements": vocabulary.filter { $0.replacement != nil }.count,
      "keyterms": keyterms.count,
    ])
    func fixed(_ text: String) -> String {
      let result = Vocabulary.apply(text, vocabulary)
      Events.add(events, "dictionary.applied", ["changed": result != text, "chars": result.count])
      return result
    }
    func timed(_ name: String, fallback: Bool = false, _ body: () throws -> String) throws -> String {
      let started = Date()
      Events.add(events, "engine.start", [
        "engine": name, "model": name == "deepgram" ? deepgramModel : "", "fallback": fallback,
        "audioBytes": Events.bytes(file),
      ])
      do {
        let text = try body()
        Events.add(events, "engine.end", [
          "engine": name, "ms": Events.ms(since: started), "chars": text.count,
          "status": name == "deepgram" ? 200 : 0,
        ])
        return text
      } catch {
        Events.add(events, "engine.failed", [
          "engine": name, "ms": Events.ms(since: started), "error": "\(error.localizedDescription)",
        ])
        throw error
      }
    }
    guard chosen != "apple" else {
      return Result(text: fixed(try timed("apple") { try apple(file) }), engine: "apple", fallback: false)
    }
    do {
      let text = try timed(chosen) {
        try chosen == "command" ? command(file) : deepgram(file, keyterms: keyterms)
      }
      return Result(
        text: fixed(text), engine: chosen, model: chosen == "deepgram" ? deepgramModel : nil,
        fallback: false)
    } catch {
      log("\(chosen) failed, falling back to Apple Speech: \(error.localizedDescription)")
      let text = try timed("apple", fallback: true) { try apple(file) }
      return Result(text: fixed(text), engine: "apple", fallback: true)
    }
  }

  static func apple(_ file: URL) throws -> String {
    try value(run(Config.current.appleSpeechHelper, ["transcribe", "en-US", file.path]))
  }

  static func command(_ file: URL) throws -> String {
    guard let path = Config.current.speechCommand else {
      throw Failure("speechEngine is command but speechCommand is not set")
    }
    return try value(run(path, [file.path]))
  }

  private static func value(_ json: String) throws -> String {
    struct Output: Decodable { let value: String }
    return try JSONDecoder().decode(Output.self, from: Data(json.utf8)).value.trimmed
  }

  /// DEEPGRAM_API_KEY from the environment, else `deepgramKeyFile`: the key alone, or an env
  /// file with a DEEPGRAM_API_KEY= line.
  static func deepgramKey() -> String? {
    if let key = ProcessInfo.processInfo.environment["DEEPGRAM_API_KEY"], !key.isEmpty { return key }
    guard let contents = try? String(contentsOf: keySource, encoding: .utf8) else { return nil }
    let quotes = CharacterSet(charactersIn: "\"' \r\n")
    guard contents.contains("DEEPGRAM_API_KEY=") else {
      let key = contents.trimmingCharacters(in: quotes)
      return key.isEmpty || key.contains("\n") ? nil : key
    }
    for line in contents.split(separator: "\n") where line.hasPrefix("DEEPGRAM_API_KEY=") {
      let key = line.dropFirst("DEEPGRAM_API_KEY=".count).trimmingCharacters(in: quotes)
      return key.isEmpty ? nil : key
    }
    return nil
  }

  static func deepgram(_ file: URL, keyterms: [String] = []) throws -> String {
    guard let key = deepgramKey() else { throw Failure("no DEEPGRAM_API_KEY in \(keySource.path)") }
    var url = URLComponents(string: "https://api.deepgram.com/v1/listen")!
    url.queryItems =
      [
        URLQueryItem(name: "model", value: deepgramModel),
        URLQueryItem(name: "language", value: "en"),
        URLQueryItem(name: "smart_format", value: "true"),
        URLQueryItem(name: "punctuate", value: "true"),
      ] + keyterms.map { URLQueryItem(name: "keyterm", value: $0) }
    var request = URLRequest(url: url.url!)
    request.httpMethod = "POST"
    request.timeoutInterval = 60
    request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
    request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
    let audio = try Data(contentsOf: file)
    let (body, response) = try blocking {
      try await URLSession.shared.upload(for: request, from: audio)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
      throw Failure("Deepgram returned \(status): \(String(decoding: body.prefix(300), as: UTF8.self))")
    }
    struct Reply: Decodable {
      struct Results: Decodable { let channels: [Channel] }
      struct Channel: Decodable { let alternatives: [Alternative] }
      struct Alternative: Decodable { let transcript: String }
      let results: Results
    }
    let reply = try JSONDecoder().decode(Reply.self, from: body)
    return (reply.results.channels.first?.alternatives.first?.transcript ?? "").trimmed
  }
}

extension Recording {
  /// Transcribes the saved audio and saves the result for review. Never sends anything.
  mutating func transcribe(engine: String? = nil) throws {
    let result = try Speech.transcribe(audio, engine: engine, events: folder)
    if result.text.isEmpty, meta.images.isEmpty {
      Events.add(folder, "transcribe.empty", ["audioSeconds": meta.duration ?? 0])
      throw Failure("heard no speech")
    }
    meta.transcript = result.text
    meta.engine = result.engine
    meta.model = result.model
    meta.fallback = result.fallback
    meta.status = .transcribed
    meta.failedStep = nil
    meta.error = nil
    try save()
  }
}

extension String {
  var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
