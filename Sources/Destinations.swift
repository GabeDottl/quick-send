import Foundation

enum Desktop {
  static func isAddress(_ value: String) -> Bool {
    value.hasPrefix("codex:") || value.hasPrefix("claude:")
  }

  static func resolve(_ value: String, codexHome: URL = expand("~/.codex"),
    claudeHome: URL = expand("~/Library/Application Support/Claude/claude-code-sessions")) throws -> String {
    if value.hasPrefix("codex:") {
      var id = String(value.dropFirst("codex:".count))
      if id == "last-viewed" {
        let raw = try query(codexHome.appendingPathComponent(".codex-global-state.sqlite"),
          "select value from settings where key = 'desktop-last-route-v1' limit 2")
        guard let state = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]),
          let route = state as? String ?? (state as? [String: Any])?["route"] as? String,
          let match = route.range(of: #"^/local/[0-9a-fA-F-]{36}$"#, options: .regularExpression)
        else { throw Failure("Open a local thread in Codex Desktop before sending.") }
        id = String(route[match].dropFirst("/local/".count))
      }
      _ = try codexTitle(id, home: codexHome)
      return "codex:" + id.lowercased()
    }
    return "claude:" + (try claudeSession(String(value.dropFirst("claude:".count)), root: claudeHome).id)
  }

  static func label(_ address: String) throws -> String {
    if address.hasPrefix("codex:") {
      return "Codex · " + (try codexTitle(String(address.dropFirst("codex:".count)), home: expand("~/.codex")))
    }
    return "Claude · " + (try claudeSession(String(address.dropFirst("claude:".count))).title)
  }

  private static func query(_ file: URL, _ sql: String) throws -> String {
    try run("/usr/bin/sqlite3", ["-readonly", file.path, sql])
  }

  private static func codexTitle(_ id: String, home: URL) throws -> String {
    guard UUID(uuidString: id) != nil else { throw Failure("Expected a Codex Desktop thread ID.") }
    let title = try query(home.appendingPathComponent("state_5.sqlite"), """
      select coalesce(nullif(title, ''), 'Untitled thread') from threads
      where id = '\(id.lowercased())' and archived = 0 and originator = 'Codex Desktop'
        and source = 'vscode' and attached_thread_parent_id is null
      """)
    guard !title.isEmpty else { throw Failure("No open local Codex Desktop thread matches that ID.") }
    return title
  }

  private static func claudeSession(_ id: String,
    root: URL = expand("~/Library/Application Support/Claude/claude-code-sessions")) throws -> (id: String, title: String) {
    let uuid = id.hasPrefix("local_") ? String(id.dropFirst(6)) : id
    let lastViewed = id == "last-viewed"
    guard lastViewed || UUID(uuidString: uuid) != nil else { throw Failure("Expected a Claude Code Desktop session ID.") }
    let fm = FileManager.default
    var matches: [(id: String, title: String, focused: Double)] = []
    let config = root.deletingLastPathComponent().appendingPathComponent("config.json")
    let data = try Data(contentsOf: config)
    guard let profile = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let account = profile["lastKnownAccountUuid"] as? String, UUID(uuidString: account) != nil,
      let org = profile["lastActiveOrgUuid"] as? String, UUID(uuidString: org) != nil
    else { throw Failure("Open Claude Code Desktop to select a local account.") }
    let directory = root.appendingPathComponent(account).appendingPathComponent(org)
    for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
      guard let data = try? Data(contentsOf: file),
        let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let native = row["cliSessionId"] as? String, UUID(uuidString: native) != nil,
        row["isArchived"] as? Bool != true,
        row["sshConfig"] == nil || row["sshConfig"] is NSNull,
        row["sessionId"] as? String == file.deletingPathExtension().lastPathComponent,
        lastViewed || native.lowercased() == uuid.lowercased()
          || file.deletingPathExtension().lastPathComponent == "local_" + uuid.lowercased()
      else { continue }
      matches.append((native.lowercased(), row["title"] as? String ?? "Untitled session",
        row["lastFocusedAt"] as? Double ?? 0))
    }
    if lastViewed {
      let ordered = matches.filter { $0.focused > 0 }.sorted { $0.focused > $1.focused }
      guard let match = ordered.first, ordered.dropFirst().first?.focused != match.focused else {
        throw Failure("Open a local session in Claude Code Desktop before sending.")
      }
      return (match.id, match.title)
    }
    guard matches.count == 1, let match = matches.first else {
      throw Failure("No unique open Claude Code Desktop session matches that ID.")
    }
    return (match.id, match.title)
  }

  struct Activity: Decodable {
    let id: String
    let target: String
    let result: String
    let error: String?
    let route: String?

    var outcome: String? {
      if result == "delivered" || result == "failed" { return result }
      if result == "queued" && route == "cx session send" { return "tracker" }
      return nil
    }
  }

  static func activity(for ids: Set<String>,
    inbox: URL = expand(ProcessInfo.processInfo.environment["AGENT_INBOX"] ?? "~/.agent-inbox")) -> [String: Activity] {
    guard let log = try? String(contentsOf: inbox.appendingPathComponent("activity.jsonl"),
      encoding: .utf8) else { return [:] }
    let decoder = JSONDecoder()
    var results: [String: Activity] = [:]
    for line in log.split(separator: "\n") where line.contains("human:quick-send") {
      if let row = try? decoder.decode(Activity.self, from: Data(line.utf8)),
        ids.contains(row.id), row.outcome != nil {
        results[row.id] = row
      }
    }
    return results
  }

  static func send(_ body: String, to address: String, key: String) throws -> (id: String, state: String) {
    let executable = expand(Config.current.messageAgent)
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      throw Failure("Set messageAgent to the executable path for message-agent in config.json.")
    }
    // LaunchAgents may only inherit the system PATH; the sender also calls cx and claude.
    let path = [executable.deletingLastPathComponent().path, expand("~/.local/bin").path,
      "/opt/homebrew/bin", "/usr/local/bin", ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]
      .joined(separator: ":")
    let output = try run("/usr/bin/env", ["PATH=" + path, executable.path, address, "-", "--from", "human:quick-send",
      "--expect-address", address, "--key", key, "--json"], stdin: body)
    let receipt = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
    guard receipt?["target"] as? String == address,
      let id = receipt?["id"] as? String, !id.isEmpty,
      let state = receipt?["state"] as? String, ["queued", "accepted", "delivered"].contains(state)
    else { throw Failure("Message Agent did not return a delivery receipt.") }
    return (id, state)
  }
}
