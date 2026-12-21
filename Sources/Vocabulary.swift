import Foundation

/// One vocabulary for every speech engine, kept in step with Monologue's dictionary.
/// Monologue entries with a replacement are "heard → written" rules; the rest are terms to
/// recognise. Terms go to Deepgram as keyterms. Replacements run on every engine's output, so
/// Deepgram, Apple and command transcripts agree.
/// Monologue's database is only ever copied, never opened in place, so nothing here can write
/// to it. Quick Send's own entries live in `extraFile` and merge in after Monologue's.
enum Vocabulary {
  struct Entry: Codable, Equatable {
    let text: String
    var replacement: String?
  }

  static var monologueDatabase = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(
      "Library/Containers/com.zeitalabs.jottleai/Data/Library/Application Support/com.zeitalabs.jottleai/Database/db.sqlite"
    )
  static var folder = Config.current.dataURL
  static var mergedFile: URL { folder.appendingPathComponent("dictionary.json") }
  static var extraFile: URL { folder.appendingPathComponent("dictionary-extra.json") }

  static let seed: [Entry] = [
    Entry(text: "T3"), Entry(text: "Quick Send"), Entry(text: "quicksend", replacement: "Quick Send"),
  ]

  /// Deepgram allows 500 keyterm tokens per request; this estimate stays well under.
  static let keytermTokenBudget = 400

  private static var entries: [Entry] = []
  private static var syncedStamp: Date?

  /// The merged entries, re-read when Monologue's database or the extra file has changed.
  static func current() -> [Entry] {
    let stamp = [monologueDatabase, sidecar("-wal"), extraFile]
      .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
      .max()
    if stamp != syncedStamp || entries.isEmpty {
      sync()
      syncedStamp = stamp
    }
    return entries
  }

  /// Reads Monologue (through a copy) and the extra file, merges, and writes dictionary.json.
  static func sync() {
    if !FileManager.default.fileExists(atPath: extraFile.path) {
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try? JSONEncoder.pretty.encode(seed).write(to: extraFile, options: .atomic)
    }
    let monologue = Config.current.monologueSync ? readMonologue() : []
    let extra = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: extraFile))) ?? []
    entries = merge(monologue, extra)
    try? JSONEncoder.pretty.encode(entries).write(to: mergedFile, options: .atomic)
    log("vocabulary: \(monologue.count) from Monologue, \(extra.count) extra, \(entries.count) merged")
  }

  /// Later lists win for the same heard text (case ignored).
  static func merge(_ lists: [Entry]...) -> [Entry] {
    var order: [String] = []
    var byKey: [String: Entry] = [:]
    for entry in lists.joined() where !entry.text.trimmed.isEmpty {
      var entry = entry
      if entry.replacement?.trimmed.isEmpty == true { entry.replacement = nil }
      let key = entry.text.lowercased()
      if byKey[key] == nil { order.append(key) }
      byKey[key] = entry
    }
    return order.compactMap { byKey[$0] }
  }

  private static func sidecar(_ suffix: String) -> URL {
    URL(fileURLWithPath: monologueDatabase.path + suffix)
  }

  private static func readMonologue() -> [Entry] {
    guard FileManager.default.fileExists(atPath: monologueDatabase.path) else { return [] }
    let copy = FileManager.default.temporaryDirectory
      .appendingPathComponent("quick-send-monologue-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: copy) }
    do {
      try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
      for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: sidecar(suffix).path) {
        try FileManager.default.copyItem(
          at: sidecar(suffix), to: copy.appendingPathComponent("db.sqlite" + suffix))
      }
      let json = try run(
        "/usr/bin/sqlite3",
        [
          "-json", copy.appendingPathComponent("db.sqlite").path,
          "select text, replacement from dictionaryWords order by timestamp",
        ])
      return json.isEmpty ? [] : try JSONDecoder().decode([Entry].self, from: Data(json.utf8))
    } catch {
      log("could not read Monologue's dictionary: \(error.localizedDescription)")
      return []
    }
  }

  /// Words to boost: plain terms and replacement targets, newest-first within the token budget.
  static func keyterms(_ entries: [Entry]) -> [String] {
    var seen = Set<String>()
    var terms: [String] = []
    var tokens = 0
    for term in entries.reversed().map({ $0.replacement ?? $0.text }) {
      guard seen.insert(term.lowercased()).inserted else { continue }
      let cost = term.split(separator: " ").count + term.count / 6 + 1
      if tokens + cost > keytermTokenBudget { break }
      tokens += cost
      terms.append(term)
    }
    return terms
  }

  /// Applies every "heard → written" rule as a whole-word, case-insensitive match, longest first.
  /// Terms whose casing is not ordinary ("Blue Harbor", "T3", "OpenAI") are restored too, since
  /// engines recognise them but write "blue harbor". Ordinary words like "Muse" are left alone.
  static func apply(_ text: String, _ entries: [Entry]) -> String {
    var result = text
    let casing = entries.filter { $0.replacement == nil && hasDistinctCasing($0.text) }
      .map { ($0.text, $0.text) }
    let rules = (entries.compactMap { entry in entry.replacement.map { (entry.text, $0) } } + casing)
      .sorted { $0.0.count > $1.0.count }
    for (heard, written) in rules {
      let pattern = "(?<![\\w])" + NSRegularExpression.escapedPattern(for: heard) + "(?![\\w])"
      guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
        continue
      }
      result = regex.stringByReplacingMatches(
        in: result, range: NSRange(result.startIndex..., in: result),
        withTemplate: NSRegularExpression.escapedTemplate(for: written))
    }
    return result
  }
}

private func hasDistinctCasing(_ term: String) -> Bool {
  term.contains(" ") || term.dropFirst().contains(where: \.isUppercase) || term.contains(where: \.isNumber)
}

extension JSONEncoder {
  static var pretty: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
  }
}
