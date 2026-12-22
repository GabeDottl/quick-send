// The menu bar popover: recent messages as cards, modeled on Monologue's dictation history.
// A card that failed or was interrupted says so and keeps Retry in view.
import AVFoundation
import AppKit
import CoreAudio
import SwiftUI

// MARK: Microphones

struct InputDevice: Hashable {
  let id: AudioDeviceID
  let uid: String
  let name: String
}

enum Microphones {
  static let defaultsKey = "inputDeviceUID"

  static var selectedUID: String? {
    get { UserDefaults.standard.string(forKey: defaultsKey) }
    set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
  }

  static func all() -> [InputDevice] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let system = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
      var streams = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain)
      var streamBytes: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamBytes) == noErr,
        streamBytes > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
        let name = string(id, kAudioObjectPropertyName)
      else { return nil }
      return InputDevice(id: id, uid: uid, name: name)
    }
  }

  /// Points the engine's input at the chosen device; the system default when none is chosen.
  /// Returns the device's name, for the event trail.
  @discardableResult
  static func apply(to engine: AVAudioEngine) -> String {
    guard let unit = engine.inputNode.audioUnit else { return "no input unit" }
    let devices = all()
    let chosen = devices.first(where: { $0.uid == selectedUID })
    var id = chosen?.id ?? systemDefault()
    guard id != kAudioObjectUnknown else { return "none" }
    let status = AudioUnitSetProperty(
      unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
      UInt32(MemoryLayout<AudioDeviceID>.size))
    if status != noErr { log("could not select microphone \(id): OSStatus \(status)") }
    let name = devices.first { $0.id == id }?.name ?? "device \(id)"
    return chosen == nil ? "\(name) (system default)" : name
  }

  private static func systemDefault() -> AudioDeviceID {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var id = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
    return id
  }

  private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector)
    -> String?
  {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else {
      return nil
    }
    return value?.takeRetainedValue() as String?
  }
}

// MARK: Model

final class RecentModel: ObservableObject {
  @Published var recordings: [Recording] = []
  @Published var playing: URL?
  @Published var microphones: [InputDevice] = []
  @Published var selectedMicrophone: String?
  @Published var threads: [(id: String, title: String)] = []
  private var sound: NSSound?

  func reload() {
    recordings = Array(Store.all().prefix(25))
    let pending = recordings.filter { $0.meta.desktopDeliveryPending }
    if !pending.isEmpty {
      deliveryQueue.async { [weak self] in
        let activity = Desktop.activity(for: Set(pending.compactMap { $0.meta.desktopMessageID }))
        var changed = false
        for saved in pending {
          guard var recording = Store.load(saved.folder), recording.meta.desktopDeliveryPending,
            let id = recording.meta.desktopMessageID, let row = activity[id],
            row.target == recording.meta.target, let outcome = row.outcome else { continue }
          recording.meta.desktopReceipt = outcome
          if outcome == "failed" {
            recording.meta.status = .failed
            recording.meta.sentAt = nil
            recording.meta.failedStep = .send
            recording.meta.error = row.error ?? "Message Agent could not deliver this message."
            recording.meta.dispatchKey = UUID().uuidString
          }
          if (try? recording.save()) != nil { changed = true }
        }
        if changed {
          DispatchQueue.main.async { [weak self] in
            self?.recordings = Array(Store.all().prefix(25))
          }
        }
      }
    }
    threads = (try? T3.recentThreads()) ?? []
    microphones = Microphones.all()
    selectedMicrophone = Microphones.selectedUID
  }

  func togglePlay(_ recording: Recording) {
    if playing == recording.audio {
      sound?.stop()
      playing = nil
      return
    }
    sound?.stop()
    sound = NSSound(contentsOf: recording.audio, byReference: true)
    sound?.play()
    playing = recording.audio
  }
}

extension Recording {
  var duration: TimeInterval? {
    guard hasAudio, let file = try? AVAudioFile(forReading: audio) else { return nil }
    return Double(file.length) / file.fileFormat.sampleRate
  }

  var wordCount: Int {
    (meta.transcript ?? "").split(whereSeparator: \.isWhitespace).count
  }

  /// A problem the card must show, and how to say it.
  var problem: (text: String, color: Color)? {
    switch meta.status {
    case .failed:
      let step = meta.failedStep == .transcribe ? "Transcription failed" : "Send failed"
      return ("\(step): \(meta.error ?? "unknown error")", Color(red: 0.85, green: 0.3, blue: 0.3))
    case .recorded, .transcribed:
      let text = meta.recovered ? "Recovered after an interruption. Not sent yet." : "Not sent yet."
      return (text, Color(red: 0.9, green: 0.62, blue: 0.2))
    case .cancelled: return ("Cancelled. Saved here in case you want it.", Color(white: 0.55))
    case .sent where meta.desktopReceipt == "queued":
      return ("Queued for delivery.", .secondary)
    case .sent where meta.desktopReceipt == "tracker":
      return ("Handed to Desktop delivery queue.", .secondary)
    case .sent where meta.desktopReceipt == "accepted":
      return ("Accepted for delivery.", .secondary)
    case .sent where meta.fallback == true:
      return ("Sent, transcribed by the Apple fallback. Retry re-runs the selected engine.",
        Color(red: 0.9, green: 0.62, blue: 0.2))
    case .recording, .sent: return nil
    }
  }
}

// MARK: Views

struct RecentView: View {
  @ObservedObject var model: RecentModel
  let retry: (Recording) -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Dictations").font(.system(size: 13, weight: .semibold))
        Spacer()
        Text("⌃Space voice · ⌃⇧Space text")
          .font(.system(size: 11)).foregroundColor(.secondary)
      }
      .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
      if model.recordings.isEmpty {
        Text("Nothing yet. Press Control+Space to dictate.")
          .foregroundColor(.secondary).frame(maxWidth: .infinity, minHeight: 120)
      } else {
        ScrollView {
          LazyVStack(spacing: 10) {
            ForEach(model.recordings, id: \.id) { recording in
              Card(recording: recording, model: model, retry: retry)
            }
          }
          .padding(.horizontal, 12).padding(.bottom, 12)
        }
      }
      Divider()
      Footer(model: model)
    }
    .frame(width: 400, height: 560)
  }
}

struct Card: View {
  let recording: Recording
  @ObservedObject var model: RecentModel
  let retry: (Recording) -> Void
  @State private var expanded = false
  @State private var hovering = false
  @State private var copied = false
  @State private var editing = false
  @State private var draft = ""

  private static let time: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "MMM d, h:mm a"
    return formatter
  }()

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: recording.meta.kind == "text" ? "keyboard" : "waveform")
          .foregroundColor(.secondary)
        Text(recording.meta.targetTitle ?? "No thread yet")
          .font(.system(size: 12, weight: .medium)).lineLimit(1)
        Spacer()
        Text(details).font(.system(size: 11)).foregroundColor(.secondary)
      }
      if let problem = recording.problem {
        HStack(alignment: .top, spacing: 8) {
          Text(problem.text).font(.system(size: 11, weight: .medium)).foregroundColor(problem.color)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          if recording.retryStep != nil {
            Button { retry(recording) } label: {
              Label(retryLabel, systemImage: recording.retryStep == .transcribe ? "arrow.clockwise" : "arrow.up")
            }
            .controlSize(.small)
            .help(recording.retryStep == .transcribe ? "Transcribe again; nothing is sent" : "Send the transcript and images")
          }
        }
      }
      if editing {
        TextEditor(text: $draft).font(.system(size: 13)).frame(minHeight: 70)
          .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.2)))
        HStack {
          Spacer()
          Button("Cancel") { editing = false }.controlSize(.small)
          Button("Save") { saveEdit() }.controlSize(.small).keyboardShortcut(.defaultAction)
        }
      } else if let text = recording.meta.transcript, !text.isEmpty {
        Text(text).font(.system(size: 13)).lineLimit(expanded ? nil : 3)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
        if text.count > 160 {
          Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
            .buttonStyle(.plain).font(.system(size: 11)).foregroundColor(.secondary)
        }
      } else if recording.hasAudio {
        Text("No transcript yet").font(.system(size: 13)).foregroundColor(.secondary)
      }
      if !recording.imageFiles.isEmpty {
        HStack(spacing: 6) {
          ForEach(recording.imageFiles, id: \.self) { file in
            Image(nsImage: NSImage(contentsOf: file) ?? NSImage()).resizable()
              .aspectRatio(contentMode: .fill).frame(width: 44, height: 28)
              .clipShape(RoundedRectangle(cornerRadius: 4))
          }
        }
      }
      HStack(spacing: 14) {
        icon(copied ? "checkmark" : "doc.on.doc", "Copy transcript") { copy() }
          .disabled(recording.meta.transcript?.isEmpty ?? true)
        icon("pencil", "Edit the transcript before sending") {
          draft = recording.meta.transcript ?? ""
          editing = true
        }
        .disabled(recording.meta.desktopDeliveryPending)
        if recording.hasAudio {
          icon("arrow.clockwise", "Transcribe again; nothing is sent") { retranscribe() }
            .disabled(recording.meta.desktopDeliveryPending)
          icon(model.playing == recording.audio ? "stop.fill" : "play.fill", "Play audio") {
            model.togglePlay(recording)
          }
        }
        Spacer()
        Menu {
          if recording.retryStep != nil { Button(retryLabel) { retry(recording) } }
          if recording.meta.status == .sent && !recording.meta.desktopDeliveryPending { Button("Send again") { resend() } }
          if recording.hasAudio && !recording.meta.desktopDeliveryPending {
            Menu("Retry with") {
              ForEach(Speech.engines, id: \.self) { engine in
                Button(engine.capitalized) { retranscribe(engine: engine) }
              }
            }
          }
          Menu("Send to") {
            ForEach(model.threads, id: \.id) { thread in
              Button(thread.title) { History.send(recording, to: thread.id) }
            }
          }
          Button("Reveal in Finder") { reveal() }
          Button("Copy debug info") { History.copyDebugInfo(recording) }
        } label: {
          Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      }
      .foregroundColor(.secondary)
      .opacity(hovering ? 1 : 0)
    }
    .padding(12)
    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .stroke(recording.problem?.color.opacity(0.6) ?? Color.primary.opacity(0.1), lineWidth: 1)
    )
    .onHover { hovering = $0 }
  }

  private var details: String {
    var parts = [Self.time.string(from: recording.meta.createdAt)]
    if let duration = recording.duration {
      let seconds = Int(duration.rounded())
      parts.append(seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s")
    }
    if recording.wordCount > 0 { parts.append("\(recording.wordCount) words") }
    if let engine = recording.meta.engineLabel { parts.append(engine) }
    return parts.joined(separator: " · ")
  }

  private var retryLabel: String { recording.retryStep == .transcribe ? "Retry" : "Send" }

  private func icon(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: symbol) }.buttonStyle(.plain).help(help)
  }

  private func copy() {
    guard let text = recording.meta.transcript else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    copied = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
  }

  private func retranscribe(engine: String? = nil) { History.retranscribe(recording, engine: engine) }

  private func resend() { History.send(recording, to: nil) }

  /// Saves an edited transcript; anything not yet sent is then ready to Send.
  private func saveEdit() {
    guard recording.meta.status != .recording else { return }
    let folder = recording.folder
    let transcript = draft.trimmed
    editing = false
    deliveryQueue.async {
      guard var edited = Store.load(folder), edited.meta.status != .recording,
        !edited.meta.desktopDeliveryPending else { return }
      edited.meta.transcript = transcript
      if edited.meta.status != .sent {
        edited.meta.status = .transcribed
        edited.meta.failedStep = nil
        edited.meta.error = nil
      }
      try? edited.save()
      DispatchQueue.main.async { model.reload() }
    }
  }

  private func reveal() {
    let file = recording.hasAudio ? recording.audio : recording.folder.appendingPathComponent("meta.json")
    NSWorkspace.shared.activateFileViewerSelecting([file])
  }
}

struct Footer: View {
  @ObservedObject var model: RecentModel

  var body: some View {
    HStack(spacing: 8) {
      Button {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/T3 Code (Beta).app"))
      } label: {
        Image(systemName: "arrow.up.right.square")
      }
      .help("Open T3")
      Picker(selection: microphone) {
        Text("System default").tag(String?.none)
        ForEach(model.microphones, id: \.uid) { Text($0.name).tag(Optional($0.uid)) }
      } label: {
        Image(systemName: "mic")
      }
      .frame(maxWidth: 200)
      Picker(selection: speechEngine) {
        ForEach(Speech.engines, id: \.self) { Text($0.capitalized).tag($0) }
      } label: {
        Image(systemName: "waveform")
      }
      .frame(maxWidth: 130)
      .help("Speech engine")
      Spacer()
      Menu {
        Button("Open in Window") { history.show() }
        Button("Open Recordings Folder") {
          try? FileManager.default.createDirectory(at: Store.root, withIntermediateDirectories: true)
          NSWorkspace.shared.open(Store.root)
        }
        Button("Quit Quick Send") { NSApp.terminate(nil) }
      } label: {
        Image(systemName: "ellipsis")
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
  }

  private var speechEngine: Binding<String> {
    Binding(get: { Speech.selected }, set: { Speech.selected = $0; model.objectWillChange.send() })
  }

  private var microphone: Binding<String?> {
    Binding(
      get: { model.selectedMicrophone },
      set: {
        Microphones.selectedUID = $0
        model.selectedMicrophone = $0
      })
  }
}

// MARK: History window and the usage bar

/// The full list, opened from the usage bar's "Open dictations".
final class History {
  let model = RecentModel()
  private lazy var window: NSWindow = {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 560),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered,
      defer: false)
    window.title = "Dictations"
    window.isReleasedWhenClosed = false
    window.contentViewController = NSHostingController(
      rootView: RecentView(model: model, retry: { History.act($0) }))
    window.center()
    return window
  }()

  /// A quiet menu bar icon that drops down the same list; it shows a dot while anything from
  /// the last day is unsent.
  private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private lazy var popover: NSPopover = {
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentSize = NSSize(width: 400, height: 560)
    popover.contentViewController = NSHostingController(
      rootView: RecentView(model: model, retry: { History.act($0) }))
    return popover
  }()

  init() {
    statusItem.button?.target = self
    statusItem.button?.action = #selector(toggleMenu)
    statusItem.button?.toolTip = "Quick Send dictations"
    updateIcon()
  }

  @objc private func toggleMenu() {
    if popover.isShown { popover.performClose(nil) } else { showMenu() }
  }

  func showMenu() {
    guard let button = statusItem.button else { return show() }
    model.reload()
    NSApp.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
  }

  func show() {
    popover.performClose(nil)
    model.reload()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func refresh() {
    if window.isVisible || popover.isShown { model.reload() }
    updateIcon()
  }

  private func updateIcon() {
    let dayAgo = Date().addingTimeInterval(-24 * 3600)
    let unsent = Store.all().contains {
      $0.meta.createdAt > dayAgo && [.failed, .recorded, .transcribed].contains($0.meta.status)
    }
    let image = NSImage(
      systemSymbolName: unsent ? "waveform.badge.exclamationmark" : "waveform",
      accessibilityDescription: "Quick Send dictations")
    image?.isTemplate = true
    statusItem.button?.image = image
  }

  /// Meta plus the event trail, ready to paste to an agent.
  static func copyDebugInfo(_ recording: Recording) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(Events.debugInfo(recording), forType: .string)
    Events.add(recording.folder, "debug.copied")
    Toast.show("Debug info copied")
  }

  /// The card's main button. Retry only transcribes; the card then offers Send.
  static func act(_ recording: Recording) {
    Events.add(recording.folder, "retry", [
      "status": recording.meta.status.rawValue,
      "step": recording.retryStep.map { "\($0)" } ?? "none",
    ])
    recording.retryStep == .transcribe ? retranscribe(recording) : send(recording, to: nil)
  }

  /// Transcribes the saved audio again, with `engine` or the selected one. Never sends.
  static func retranscribe(_ recording: Recording, engine: String? = nil) {
    Events.add(recording.folder, "retranscribe", ["engine": engine ?? "selected"])
    Toast.show("Transcribing…")
    transcribeOnly(recording, engine: engine)
  }

  /// Sends the transcript and images, optionally to another thread.
  static func send(_ original: Recording, to threadId: String?) {
    guard original.meta.status != .recording else { return }
    Events.add(original.folder, "send.requested", [
      "status": original.meta.status.rawValue, "thread": threadId ?? "saved or configured",
    ])
    Toast.show("Sending…")
    deliver(original, fromHistory: true, retarget: threadId)
  }
}

/// Other apps (a usage bar, say) can show these recordings and ask this app to act on them.
///   <bundle id>.deliver  userInfo: folder (path); action "transcribe", "send" or "debug"
///     (copies the debug info);
///     target (thread id) implies send; engine implies transcribe. No action: the card's button.
///   <bundle id>.history  opens the full list
func listenForUsageBar() {
  let center = DistributedNotificationCenter.default()
  center.addObserver(
    forName: Notification.Name(Config.notificationPrefix + ".deliver"), object: nil, queue: .main
  ) { note in
    guard let path = note.userInfo?["folder"] as? String,
      let recording = Store.load(URL(fileURLWithPath: path)),
      recording.folder.deletingLastPathComponent().standardizedFileURL
        == Store.root.standardizedFileURL
    else {
      log("ignored a deliver request for an unknown folder")
      return
    }
    let info = note.userInfo ?? [:]
    let action = info["action"] as? String
    Events.add(recording.folder, "usagebar.request", ["action": action ?? "act"])
    if action == "debug" {
      History.copyDebugInfo(recording)
    } else if action == "send" || info["target"] != nil {
      History.send(recording, to: info["target"] as? String)
    } else if action == "transcribe" || info["engine"] != nil {
      History.retranscribe(recording, engine: info["engine"] as? String)
    } else {
      History.act(recording)
    }
  }
  center.addObserver(
    forName: Notification.Name(Config.notificationPrefix + ".history"), object: nil, queue: .main
  ) { _ in history.show() }
}
