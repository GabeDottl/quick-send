// Quick Send: global hotkeys that message coding sessions from any app.
//   Control+Shift+Space  floating text box; Enter sends to the text target.
//   Control+Space        voice: press to record, press again (or ✓) to send; X or Escape cancels.
// Both can attach screenshots. Every message is saved under Store.root before it is sent, and
// the menu bar icon retries, copies or reveals any of them.
// Hotkeys use Carbon RegisterEventHotKey, so no Accessibility permission. Voice needs Microphone
// and screenshots need Screen Recording. Transcription: see Speech.swift.
//
// Settings: Config.swift and config.example.json.
import AVFoundation
import AppKit
import Carbon.HIToolbox
import SwiftUI

func configuredTarget(for kind: Kind) -> String {
  kind == .text ? Config.current.textTarget : Config.current.voiceTarget
}

func resolveTarget(for kind: Kind) throws -> String {
  let value = configuredTarget(for: kind)
  if Desktop.isAddress(value) { return try Desktop.resolve(value) }
  return value == "last" ? try T3.lastVisitedThread() : value
}

func targetTitle(_ address: String) throws -> String? {
  if Desktop.isAddress(address) { return try Desktop.label(address) }
  return T3.title(of: address)
}

/// Starts on the hotkey and lets capture continue while Desktop metadata is read.
final class DesktopLookup {
  private let group = DispatchGroup()
  private var resolved: Result<(address: String, title: String), Error> =
    .failure(Failure("Desktop destination lookup did not finish."))

  init(_ selector: String) {
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      self.resolved = Result {
        let address = try Desktop.resolve(selector)
        return (address, try Desktop.label(address))
      }
      self.group.leave()
    }
  }

  func notify(_ completion: @escaping () -> Void) {
    group.notify(queue: .main, execute: completion)
  }

  func result() -> Result<(address: String, title: String), Error> {
    group.wait()
    return resolved
  }
}

func pinTarget(_ lookup: DesktopLookup, on recording: inout Recording) {
  switch lookup.result() {
  case .success(let destination):
    recording.meta.target = destination.address
    recording.meta.dispatchKey = UUID().uuidString
    recording.meta.targetTitle = destination.title
    recording.meta.targetError = nil
  case .failure(let error):
    recording.meta.targetError = error.localizedDescription
  }
}

// MARK: Delivery

let deliveryQueue = DispatchQueue(label: "quick-send.delivery")

/// Takes a saved message as far as it can go: transcribe if needed, resolve the target, send.
/// Every step is written to meta.json first, so a failure leaves a retryable record.
/// `engine` overrides the selected speech engine for this one delivery.
func deliver(_ recording: Recording, engine: String? = nil, desktopLookup: DesktopLookup? = nil,
  fromHistory: Bool = false, retarget: String? = nil) {
  Events.add(recording.folder, "deliver.queued", [
    "status": recording.meta.status.rawValue, "engine": engine ?? "selected",
    "hasTranscript": recording.meta.transcript != nil, "attachments": recording.meta.images,
  ])
  deliveryQueue.async {
    guard var latest = Store.load(recording.folder), latest.meta.status != .recording else { return }
    if fromHistory {
      if latest.meta.desktopDeliveryPending && retarget == nil { return }
      if (latest.meta.status == .sent) != (recording.meta.status == .sent) { return }
      if latest.meta.status == .sent || latest.meta.status == .cancelled {
        latest.meta.status = latest.meta.transcript == nil ? .recorded : .transcribed
      }
      if retarget != nil || recording.meta.status == .sent {
        latest.meta.dispatchKey = UUID().uuidString
        latest.meta.desktopReceipt = nil
        latest.meta.desktopMessageID = nil
      }
      if let retarget {
        latest.meta.targetError = nil
        latest.meta.target = retarget
        latest.meta.targetTitle = nil
      }
      latest.meta.recovered = false
      try? latest.save()
    } else if latest.meta.status == .sent {
      return
    }
    var recording = latest
    if let desktopLookup {
      pinTarget(desktopLookup, on: &recording)
      try? recording.save()
    }
    func fail(_ step: Meta.Step, _ error: Error) {
      recording.meta.status = .failed
      recording.meta.failedStep = step
      recording.meta.error = error.localizedDescription
      try? recording.save()
      Events.add(recording.folder, "failed", ["step": "\(step)", "error": "\(error)"])
      DispatchQueue.main.async {
        NSSound(named: "Basso")?.play()
        let to = recording.meta.targetTitle.map { " to \($0)" } ?? ""
        Toast.show(
          "Not sent\(to): \(error.localizedDescription)\nSaved. Retry from Dictations in the usage bar.",
          isError: true)
        history.refresh()
      }
    }

    if recording.meta.transcript == nil, recording.hasAudio {
      do { try recording.transcribe(engine: engine) } catch { return fail(.transcribe, error) }
    }
    do {
      let kind = Kind(rawValue: recording.meta.kind) ?? .voice
      let how = recording.meta.target != nil ? "saved with the recording" : "configured target"
      if let error = recording.meta.targetError { throw Failure(error) }
      if recording.meta.target == nil && Desktop.isAddress(configuredTarget(for: kind)) {
        throw Failure("Open a new Quick Send draft to select a Desktop destination.")
      }
      let threadId = try recording.meta.target ?? resolveTarget(for: kind)
      recording.meta.target = threadId
      if recording.meta.targetTitle == nil { recording.meta.targetTitle = try targetTitle(threadId) }
      try? recording.save()
      Events.add(recording.folder, "target", [
        "thread": threadId, "title": recording.meta.targetTitle ?? "unknown", "how": how,
      ])
      if Desktop.isAddress(threadId) {
        guard recording.meta.images.isEmpty else {
          throw Failure("Desktop delivery supports text only. Your attachments are saved in Dictations.")
        }
        let key = recording.meta.dispatchKey ?? UUID().uuidString
        recording.meta.dispatchKey = key
        try recording.save()
        let receipt = try Desktop.send(messageText(recording), to: threadId, key: key)
        recording.meta.desktopReceipt = receipt.state
        recording.meta.desktopMessageID = receipt.id
        recording.meta.status = .sent
        recording.meta.sentAt = Date()
        recording.meta.failedStep = nil
        recording.meta.error = nil
        try recording.save()
        Events.add(recording.folder, "desktop.receipt", ["thread": threadId, "state": receipt.state, "messageID": receipt.id])
        DispatchQueue.main.async {
          Toast.show("\(receipt.state.capitalized) for \(recording.meta.targetTitle ?? threadId)")
          history.refresh()
        }
        return
      }
      // A clip goes with still frames the model can see; the video is there to dig into.
      let localClip = recording.meta.localClip.flatMap { clip -> LocalClip? in
        let file = recording.folder.appendingPathComponent(clip.filename)
        guard T3.usesLocalServer, recording.meta.images.contains(clip.filename) else { return nil }
        let bytes = Events.bytes(file)
        guard bytes > 0 else { return nil }
        // Long clips and uncompressed fallbacks can exceed T3's upload limit even after processing.
        return !fromHistory || !clip.compressionFinished || bytes > T3.maxFileBytes ? clip : nil
      }
      let images = recording.imageFiles.filter {
        $0.lastPathComponent != localClip?.filename && FileManager.default.fileExists(atPath: $0.path)
      }
        .flatMap { file in
          Screenshot.isClip(file)
            ? [T3.Image(file: file, mimeType: "video/quicktime")]
              + Screenshot.frames(of: file).map { T3.Image(file: $0, mimeType: "image/jpeg") }
            : Screenshot.isSound(file)
              ? [T3.Image(file: file, mimeType: "audio/wav")]
              : [Screenshot.fitForUpload(file)].map { T3.Image(file: $0.file, mimeType: $0.mimeType) }
        }
      let text = messageText(recording, localClip: localClip)
      try T3.send(text, images: images, to: threadId, events: recording.folder)
      recording.meta.status = .sent
      recording.meta.sentAt = Date()
      recording.meta.failedStep = nil
      recording.meta.error = nil
      try? recording.save()
      Events.add(recording.folder, "sent", ["thread": threadId, "attachments": images.count])
      DispatchQueue.main.async {
        var counts = attachmentCounts(recording.imageFiles.filter { $0.lastPathComponent != localClip?.filename })
        if localClip != nil { counts.append("a video path") }
        let extra = counts.isEmpty ? "" : " with \(counts.joined(separator: " and "))"
        Toast.show("Sent to \(recording.meta.targetTitle ?? threadId)\(extra)")
        history.refresh()
      }
    } catch {
      fail(.send, error)
    }
  }
}

/// Retry from the history: transcribe and save for review, so the card can offer Send.
func transcribeOnly(_ recording: Recording, engine: String? = nil) {
  guard recording.meta.status != .recording else { return }
  deliveryQueue.async {
    guard var recording = Store.load(recording.folder), recording.meta.status != .recording,
      !recording.meta.desktopDeliveryPending else { return }
    if recording.meta.desktopReceipt != nil {
      recording.meta.dispatchKey = UUID().uuidString
      recording.meta.desktopReceipt = nil
      recording.meta.desktopMessageID = nil
    }
    recording.meta.recovered = false
    recording.meta.transcript = nil
    try? recording.save()
    do {
      try recording.transcribe(engine: engine)
      DispatchQueue.main.async {
        Toast.show("Transcribed. Review it, then Send.")
        history.refresh()
      }
    } catch {
      recording.meta.status = .failed
      recording.meta.failedStep = .transcribe
      recording.meta.error = error.localizedDescription
      try? recording.save()
      Events.add(recording.folder, "failed", ["step": "transcribe", "error": "\(error)"])
      DispatchQueue.main.async {
        Toast.show("Transcription failed: \(error.localizedDescription)", isError: true)
        history.refresh()
      }
    }
  }
}

/// Voice messages lead with a tag so the receiving agent reads the transcript as speech, which
/// can be garbled, while still taking it as the user's own request. Typed messages go as typed.
func messageText(_ recording: Recording, localClip: LocalClip? = nil) -> String {
  let transcript = recording.meta.transcript ?? ""
  guard recording.meta.kind == Kind.voice.rawValue else { return transcript }
  var parts = ["Voice dictation via Quick Send"]
  if let duration = recording.meta.duration {
    let seconds = Int(duration.rounded())
    parts.append("\(seconds / 60):\(String(format: "%02d", seconds % 60))")
  }
  parts += attachmentCounts(recording.imageFiles.filter { $0.lastPathComponent != localClip?.filename })
  var text = "[\(parts.joined(separator: " · "))]\n\n\(transcript)"
  if let localClip { text += "\n\n" + localClip.note(in: recording.folder) }
  return text
}

/// "2 images", "1 video": what a message carries, for its tag and the Sent toast.
func attachmentCounts(_ files: [URL]) -> [String] {
  let clips = files.filter(Screenshot.isClip).count
  let sounds = files.filter(Screenshot.isSound).count
  let images = files.count - clips - sounds
  return [(images, "image"), (clips, "video"), (sounds, "audio clip")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
}

// MARK: Screenshots

struct Thumbnails: View {
  let files: [URL]
  let remove: (URL) -> Void

  var body: some View {
    HStack(spacing: 8) {
      ForEach(files, id: \.self) { file in
        ZStack(alignment: .topTrailing) {
          Group {
            if Screenshot.isSound(file) {
              Image(systemName: "waveform").font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color(red: 0.35, green: 0.8, blue: 0.95))
                .frame(width: 52, height: 34).background(Color(white: 0.2))
            } else {
              Image(nsImage: Screenshot.preview(file) ?? NSImage())
                .resizable()
                .aspectRatio(contentMode: .fill)
            }
          }
            .frame(width: 52, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(white: 0.35), lineWidth: 1))
            .overlay {
              if Screenshot.isClip(file) {
                Image(systemName: "play.fill").font(.system(size: 11)).foregroundColor(.white)
                  .shadow(radius: 2)
              }
            }
          Button(action: { remove(file) }) {
            Image(systemName: "xmark")
              .font(.system(size: 7, weight: .bold))
              .foregroundColor(.white)
              .frame(width: 15, height: 15)
              .background(Circle().fill(Color(white: 0.2)))
              .overlay(Circle().stroke(Color(white: 0.4), lineWidth: 1))
          }
          .buttonStyle(.plain)
          .offset(x: 5, y: -5)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(Capsule().fill(Color(white: 0.11)))
    .overlay(Capsule().stroke(Color(white: 0.28), lineWidth: 1))
  }
}

/// The round camera and video buttons beside the pill.
/// A side button with its key under it, readable without hovering: over a game the mouse may
/// not reach the pill at all.
func keyHint(_ index: Int, _ button: some View) -> some View {
  VStack(spacing: 3) {
    button
    Text(Voice.pillKeyHints[index]).font(.system(size: 10, weight: .semibold, design: .rounded))
      .foregroundColor(.white).padding(.horizontal, 5).padding(.vertical, 1)
      .background(Capsule().fill(Color(white: 0.11)))
  }
}

func sideButton(
  _ symbol: String, help: String, active: Bool = false, action: @escaping () -> Void
) -> some View {
  Button(action: action) {
    Image(systemName: symbol)
      .font(.system(size: 13, weight: .semibold))
      .foregroundColor(.white)
      .frame(width: 36, height: 36)
      .background(Circle().fill(active ? Color(red: 0.85, green: 0.2, blue: 0.2) : Color(white: 0.11)))
      .overlay(Circle().stroke(Color(white: 0.28), lineWidth: 1))
  }
  .buttonStyle(.plain)
  .help(help)
}

func circleButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
  Button(action: action) {
    Image(systemName: symbol)
      .font(.system(size: 12, weight: .semibold))
      .foregroundColor(.white)
      .frame(width: 30, height: 30)
      .background(Circle().fill(Color(white: 0.24)))
  }
  .buttonStyle(.plain)
  .help(help)
}

// MARK: Toast

/// A short non-activating note near the bottom of the screen, naming where a message went.
enum Toast {
  private static var panel: NSPanel?
  private static var hideWork: DispatchWorkItem?

  /// `action` adds a button (and keeps the toast up longer); clicking it also hides the toast.
  static func show(
    _ text: String, isError: Bool = false, action: (String, () -> Void)? = nil
  ) {
    panel?.orderOut(nil)
    let label = HStack(spacing: 12) {
      Text(text)
        .font(.system(size: 13, weight: .medium))
        .foregroundColor(.white)
        .multilineTextAlignment(.center)
      if let (title, run) = action {
        Button {
          Toast.panel?.orderOut(nil)
          run()
        } label: {
          Text(title).font(.system(size: 13, weight: .semibold))
            .foregroundColor(Color(red: 0.45, green: 0.8, blue: 1))
        }
        .buttonStyle(.plain)
      }
    }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(isError ? Color(red: 0.55, green: 0.12, blue: 0.12) : Color(white: 0.11))
      )
      .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(white: 0.3), lineWidth: 1))
      .frame(maxWidth: 520)
      .padding(6)
    let view = NSHostingView(rootView: label)
    view.setFrameSize(view.fittingSize)
    let panel = NSPanel(
      contentRect: NSRect(origin: .zero, size: view.fittingSize),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.contentView = view
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.ignoresMouseEvents = action == nil
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    let area = activeScreen().visibleFrame
    panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 100))
    panel.orderFrontRegardless()
    self.panel = panel
    hideWork?.cancel()
    let work = DispatchWorkItem { panel.orderOut(nil) }
    hideWork = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + (isError || action != nil ? 6 : 2.5), execute: work)
  }
}

// MARK: Text box

final class Panel: NSPanel {
  override var canBecomeKey: Bool { true }
  override func cancelOperation(_ sender: Any?) { (delegate as? TextBox)?.hide() }  // Escape
}

final class TextBox: NSObject, NSTextFieldDelegate, NSWindowDelegate {
  let panel = Panel(
    contentRect: NSRect(x: 0, y: 0, width: 640, height: 56),
    styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered,
    defer: false)
  let field = NSTextField()
  let camera = NSButton()
  let video = NSButton()
  let thumbnails = NSStackView()
  let screenshot = Screenshot()
  /// Created on the first screenshot, so a capture is on disk before the message is sent.
  var draft: Recording?

  override init() {
    super.init()
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.hidesOnDeactivate = false
    panel.delegate = self
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      panel.standardWindowButton(button)?.isHidden = true
    }

    field.font = .systemFont(ofSize: 22)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.delegate = self
    camera.image = NSImage(
      systemSymbolName: "camera.fill", accessibilityDescription: "Add screenshot")
    camera.isBordered = false
    camera.contentTintColor = .secondaryLabelColor
    camera.target = self
    camera.action = #selector(takeScreenshot)
    camera.toolTip = "Add a screenshot"
    video.image = NSImage(
      systemSymbolName: "video.fill", accessibilityDescription: "Add screen recording")
    video.isBordered = false
    video.contentTintColor = .secondaryLabelColor
    video.target = self
    video.action = #selector(takeClip)
    video.toolTip = "Record the screen"
    thumbnails.orientation = .horizontal
    thumbnails.spacing = 6

    let row = NSStackView(views: [field, camera, video])
    row.orientation = .horizontal
    let stack = NSStackView(views: [row, thumbnails])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 12, right: 14)
    stack.translatesAutoresizingMaskIntoConstraints = false
    let content = panel.contentView!
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      stack.topAnchor.constraint(equalTo: content.topAnchor),
      row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
    ])
  }

  private var desktopLookup: DesktopLookup?
  private var lookingUpDesktop = false

  func show() {
    let selector = configuredTarget(for: .text)
    if Desktop.isAddress(selector) {
      if desktopLookup == nil || (field.stringValue.isEmpty && draft == nil) {
        let lookup = DesktopLookup(selector)
        desktopLookup = lookup
        lookingUpDesktop = true
        field.placeholderString = "Finding Desktop destination…"
        lookup.notify { [weak self] in
          guard let self, self.desktopLookup === lookup else { return }
          self.lookingUpDesktop = false
          let destination = try? lookup.result().get()
          self.field.placeholderString = destination.map { "Message \($0.title)" }
            ?? "Desktop destination unavailable"
        }
      }
    } else {
      let title = (try? resolveTarget(for: .text)).flatMap(T3.title(of:)) ?? "T3"
      field.placeholderString = "Message \(title)"
    }
    layoutThumbnails()
    if let screen = NSScreen.main?.visibleFrame {
      panel.setFrameOrigin(NSPoint(x: screen.midX - 320, y: screen.minY + screen.height * 0.68))
    }
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    field.currentEditor()?.moveToEndOfDocument(nil)
  }

  func toggle() {
    Events.add(draft?.folder, "hotkey.text", ["visible": panel.isVisible, "clip": screenshot.isRecordingClip])
    panel.isVisible ? hide() : show()
  }

  /// Hiding stops a screen recording, so none runs on unseen.
  func hide() {
    if screenshot.isRecordingClip { stopClip() }
    panel.orderOut(nil)
  }

  /// The box stays up while the screen records, so the stop button stays in reach.
  func windowDidResignKey(_ notification: Notification) {
    if !screenshot.isCapturing && !screenshot.isRecordingClip { panel.orderOut(nil) }
  }

  @objc func takeScreenshot() { capture(clip: false) }
  @objc func takeClip() { capture(clip: true) }

  private func capture(clip: Bool) {
    guard let draft = draft ?? (try? Store.create(status: .recording, kind: .text)) else { return }
    self.draft = draft
    let done = { [self] (file: URL?) in
      if let file {
        self.draft?.meta.images.append(file.lastPathComponent)
        try? self.draft?.save()
      }
      if sendAfterClip { return send() }
      show()
    }
    if clip {
      if screenshot.isRecordingClip { return stopClip() }
      screenshot.startClip(into: draft.folder) { [self] file in
        setClipButton(.none)
        done(file)
      }
      setClipButton(screenshot.isRecordingClip ? .recording : .none)
      return
    }
    guard !screenshot.isCapturing else { return }
    panel.orderOut(nil)
    screenshot.capture(into: draft.folder, completion: done)
  }

  /// Enter while the screen records: stop the clip, then send with it.
  private var sendAfterClip = false

  private func stopClip() {
    setClipButton(.saving)
    screenshot.stopClip()
  }

  private func setClipButton(_ state: PillModel.Clip) {
    let (symbol, tip): (String, String) =
      switch state {
      case .none: ("video.fill", "Record the screen")
      case .recording: ("stop.fill", "Stop the screen recording")
      case .saving: ("hourglass", "Saving the screen recording")
      }
    video.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
    video.contentTintColor = state == .recording ? .systemRed : .secondaryLabelColor
    video.toolTip = tip
    video.isEnabled = state != .saving
  }

  private func layoutThumbnails() {
    thumbnails.arrangedSubviews.forEach { $0.removeFromSuperview() }
    for file in draft?.imageFiles ?? [] {
      let button = NSButton(
        image: Screenshot.preview(file) ?? NSImage(), target: self,
        action: #selector(removeThumbnail(_:)))
      button.imageScaling = .scaleProportionallyUpOrDown
      button.isBordered = false
      button.toolTip = "Click to remove"
      button.identifier = NSUserInterfaceItemIdentifier(file.lastPathComponent)
      button.widthAnchor.constraint(equalToConstant: 60).isActive = true
      button.heightAnchor.constraint(equalToConstant: 40).isActive = true
      thumbnails.addArrangedSubview(button)
    }
    let hasShots = !(draft?.meta.images.isEmpty ?? true)
    thumbnails.isHidden = !hasShots
    panel.setContentSize(NSSize(width: 640, height: hasShots ? 108 : 56))
  }

  @objc func removeThumbnail(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, var draft else { return }
    draft.meta.images.removeAll { $0 == name }
    try? FileManager.default.removeItem(at: draft.folder.appendingPathComponent(name))
    try? draft.save()
    self.draft = draft
    layoutThumbnails()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    if screenshot.isRecordingClip {
      sendAfterClip = true
      stopClip()
      return true
    }
    send()
    return true
  }

  private func send() {
    sendAfterClip = false
    let message = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    Events.add(draft?.folder, "text.send", ["chars": message.count, "attachments": draft?.meta.images ?? []])
    guard !message.isEmpty || !(draft?.meta.images.isEmpty ?? true) else { return }
    guard !lookingUpDesktop else {
      Toast.show("Finding Desktop destination. Try Send again in a moment.")
      return
    }
    guard var recording = draft ?? (try? Store.create(status: .recording, kind: .text)) else {
      NSSound(named: "Basso")?.play()
      return
    }
    if let desktopLookup { pinTarget(desktopLookup, on: &recording) }
    self.desktopLookup = nil
    recording.meta.transcript = message
    recording.meta.status = .transcribed
    try? recording.save()
    draft = nil
    field.stringValue = ""
    panel.orderOut(nil)
    deliver(recording)
  }
}

// MARK: Voice

final class PillModel: ObservableObject {
  static let barCount = 28
  @Published var bars = [CGFloat](repeating: 0, count: barCount)
  @Published var shots: [URL] = []
  @Published var error: String?
  /// The screen recording: none, recording, or saving (stopped, being shrunk).
  enum Clip { case none, recording, saving }
  @Published var clip = Clip.none
  /// An audio clip is being marked: the mic button is red.
  @Published var sound = false

  func reset() {
    bars = [CGFloat](repeating: 0, count: Self.barCount)
    shots = []
    clip = .none
    sound = false
    error = nil
  }
}

struct PillView: View {
  @ObservedObject var model: PillModel
  let cancel: () -> Void
  let screenshot: () -> Void
  let clip: () -> Void
  let sound: () -> Void
  let finish: () -> Void
  let remove: (URL) -> Void

  var body: some View {
    VStack(spacing: 6) {
      if let error = model.error {
        Text(error)
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(Capsule().fill(Color(red: 0.6, green: 0.13, blue: 0.13)))
      }
      if !model.shots.isEmpty { Thumbnails(files: model.shots, remove: remove) }
      HStack(spacing: 8) {
        HStack(spacing: 10) {
          circleButton("xmark", help: "Cancel (Escape)", action: cancel)
          HStack(spacing: 2) {
            ForEach(model.bars.indices, id: \.self) { i in
              Capsule()
                .fill(Color(red: 0.35, green: 0.8, blue: 0.95))
                .frame(width: 2, height: 3 + model.bars[i] * 20)
            }
          }
          .frame(width: 112, height: 24)
          .animation(.linear(duration: 0.08), value: model.bars)
          circleButton("checkmark", help: "Send (Control+Space)", action: finish)
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(Capsule().fill(Color(white: 0.11)))
        .overlay(Capsule().stroke(Color(white: 0.28), lineWidth: 1))
        keyHint(0, sideButton("camera.fill", help: "Add a screenshot (Control+1: the whole screen)", action: screenshot))
        keyHint(1, Group { switch model.clip {
        case .none: sideButton("video.fill", help: "Record the screen (Control+2)", action: clip)
        case .recording:
          sideButton("stop.fill", help: "Stop the screen recording", active: true, action: clip)
        case .saving:
          ProgressView().controlSize(.small).colorScheme(.dark)
            .frame(width: 36, height: 36)
            .background(Circle().fill(Color(white: 0.11)))
            .overlay(Circle().stroke(Color(white: 0.28), lineWidth: 1))
            .help("Saving the screen recording")
        } })
        keyHint(2, sideButton(
          model.sound ? "stop.fill" : "mic.fill",
          help: model.sound ? "End the audio clip (Control+3)" : "Mark an audio clip to attach (Control+3)",
          active: model.sound, action: sound))
      }
    }
    .padding(6)
  }
}

/// Counts what the mic delivers, read by the start-up health check.
final class MicHealth {
  private let lock = NSLock()
  private var buffers = 0
  private var peak: Float = 0

  func record(_ value: Float) {
    lock.lock()
    buffers += 1
    peak = max(peak, value)
    lock.unlock()
  }

  func reset() {
    lock.lock()
    buffers = 0
    peak = 0
    lock.unlock()
  }

  /// Buffers counted and the loudest sample so far, for the event trail.
  func summary() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    return ["buffers": buffers, "peak": Double(peak)]
  }

  /// nil when audio is arriving; otherwise what is wrong, in words for the pill.
  func problem() -> String? {
    lock.lock()
    defer { lock.unlock() }
    if buffers == 0 { return "No audio is arriving from the microphone." }
    if peak < 0.000_5 { return "The microphone is sending silence. Check the input device." }
    return nil
  }
}

final class Voice {
  let model = PillModel()
  private var screenshot = Screenshot()
  private var pendingCaptures: [URL: (capture: Screenshot, lookup: DesktopLookup?, shouldSend: Bool)] = [:]
  private let engine = AVAudioEngine()
  private let health = MicHealth()
  private var writer: WAVWriter?
  private var recording: Recording?
  private var desktopLookup: DesktopLookup?
  private var escapeHotKey: EventHotKeyRef?
  private var hostingView: NSHostingView<PillView>?

  private lazy var pill: NSPanel = {
    let view = NSHostingView(
      rootView: PillView(
        model: model, cancel: { [unowned self] in cancel() },
        screenshot: { [unowned self] in capture(clip: false) },
        clip: { [unowned self] in capture(clip: true) },
        sound: { [unowned self] in toggleSound() },
        finish: { [unowned self] in finish() },
        remove: { [unowned self] in removeShot($0) }))
    hostingView = view
    let panel = NSPanel(
      contentRect: NSRect(origin: .zero, size: view.fittingSize),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.contentView = view
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.isMovableByWindowBackground = true
    return panel
  }()

  var isRecording: Bool { recording != nil }

  func toggle() {
    Events.add(recording?.folder, "hotkey.voice", [
      "recording": isRecording, "clip": "\(model.clip)", "capturing": screenshot.isCapturing,
    ])
    isRecording ? finish() : start()
  }

  func start() {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: break
    case .notDetermined:
      // Recording starts on the next press, not when the prompt is answered.
      AVCaptureDevice.requestAccess(for: .audio) { log($0 ? "Microphone granted" : "Microphone denied") }
      return
    default:
      NSSound(named: "Basso")?.play()
      Toast.show(
        "Microphone is off for Quick Send.\nTurn it on in System Settings > Privacy & Security > Microphone.",
        isError: true)
      return
    }
    let selector = configuredTarget(for: .voice)
    desktopLookup = Desktop.isAddress(selector) ? DesktopLookup(selector) : nil
    var recording: Recording
    let writer: WAVWriter
    do {
      recording = try Store.create(status: .recording, kind: .voice)
      writer = try WAVWriter(recording.audio)
      if desktopLookup != nil {
        recording.meta.targetError = "Desktop lookup was interrupted. Open a new draft to select a destination."
        try recording.save()
      }
    } catch {
      log("could not create a recording: \(error)")
      NSSound(named: "Basso")?.play()
      Toast.show("Could not save a recording: \(error.localizedDescription)", isError: true)
      return
    }
    let microphone = Microphones.apply(to: engine)
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    let target = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: Double(WAVWriter.sampleRate), channels: 1,
      interleaved: true)!
    guard format.sampleRate > 0, let converter = AVAudioConverter(from: format, to: target) else {
      writer.close()
      fail(recording, "No microphone input is available.")
      return
    }
    health.reset()
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { [model, health] buffer, _ in
      let level = Voice.level(buffer)
      health.record(level.peak)
      DispatchQueue.main.async {
        model.bars.removeFirst()
        model.bars.append(level.bar)
      }
      let capacity =
        AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / format.sampleRate) + 32
      guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
      var fed = false
      var error: NSError?
      converter.convert(to: out, error: &error) { _, status in
        if fed {
          status.pointee = .noDataNow
          return nil
        }
        fed = true
        status.pointee = .haveData
        return buffer
      }
      if let samples = out.int16ChannelData?[0] {
        writer.append(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
      }
    }
    do {
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      writer.close()
      fail(recording, "The microphone did not start: \(error.localizedDescription)")
      return
    }
    screenshot = Screenshot()
    self.recording = recording
    self.writer = writer
    registerEscape()
    registerPillKeys()
    model.reset()
    showPill()
    NSSound(named: "Tink")?.play()
    Events.add(recording.folder, "recording.start", [
      "microphone": microphone, "sampleRate": format.sampleRate, "channels": Int(format.channelCount),
      "frontmost": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none",
      "screenRecordingAllowed": CGPreflightScreenCaptureAccess(), "pillShown": pill.isVisible,
    ])
    watchFocus(recording.folder)

    // Fail loud within a second if the mic delivers nothing, so he does not talk into a void.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
      guard self.recording?.folder == recording.folder else { return }
      let problem = health.problem()
      Events.add(recording.folder, "mic.check", health.summary().merging(["ok": problem == nil, "problem": problem ?? ""]) { $1 })
      guard let problem else { return }
      model.error = problem
      NSSound(named: "Basso")?.play()
      resizePill()
    }
  }

  /// RMS for the waveform bar (speech sits around -50 to -10 dBFS) and the buffer's peak sample.
  static func level(_ buffer: AVAudioPCMBuffer) -> (bar: CGFloat, peak: Float) {
    guard let samples = buffer.floatChannelData?[0] else { return (0, 0) }
    let count = Int(buffer.frameLength)
    var sum: Float = 0
    var peak: Float = 0
    for i in 0..<count {
      sum += samples[i] * samples[i]
      peak = max(peak, abs(samples[i]))
    }
    let rms = sqrt(sum / Float(max(count, 1)))
    return (CGFloat(min(max((20 * log10(max(rms, 1e-6)) + 50) / 40, 0), 1)), peak)
  }

  private func fail(_ recording: Recording, _ message: String) {
    var recording = recording
    recording.meta.status = .failed
    recording.meta.failedStep = .transcribe
    recording.meta.error = message
    try? recording.save()
    Events.add(recording.folder, "failed", ["step": "record", "error": message])
    NSSound(named: "Basso")?.play()
    Toast.show(message, isError: true)
  }

  /// Every pill button has a key while recording, for when the mouse cannot reach the pill (a
  /// full-screen game holding the cursor). Registered only while recording, so they never take
  /// these keys from other apps otherwise.
  private var pillKeys: [EventHotKeyRef?] = [nil, nil, nil]
  static let pillKeyHints = ["⌃1", "⌃2", "⌃3"]

  private func registerPillKeys() {
    let actions: [(UInt32, Int, String, () -> Void)] = [
      (5, kVK_ANSI_1, "screenshot", { [unowned self] in screenshotByKey() }),
      (6, kVK_ANSI_2, "clip", { [unowned self] in capture(clip: true) }),
      (7, kVK_ANSI_3, "sound", { [unowned self] in toggleSound() }),
    ]
    for (index, (id, key, name, action)) in actions.enumerated() {
      pillKeys[index] = registerHotKey(id, key: key, modifiers: controlKey) { [unowned self] in
        Events.add(recording?.folder, "hotkey.\(name)")
        action()
      }
    }
  }

  private func unregisterPillKeys() {
    for (index, id) in [UInt32(5), 6, 7].enumerated() { unregisterHotKey(id, &pillKeys[index]) }
  }

  /// Control+1: the whole display, no selection, and the pill stays up.
  private func screenshotByKey() {
    guard let folder = recording?.folder else { return }
    screenshot.captureScreen(into: folder) { [self] file in
      captured(file, for: folder)
    }
  }

  private func registerEscape() {
    escapeHotKey = registerHotKey(3, key: kVK_Escape, modifiers: 0) { [unowned self] in cancel(via: "Escape") }
  }

  /// Frontmost-app changes while recording: focus fights show up in the trail.
  private var focusObserver: NSObjectProtocol?

  private func watchFocus(_ folder: URL) {
    focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      Events.add(folder, "focus", ["frontmost": app?.bundleIdentifier ?? app?.localizedName ?? "?"])
    }
  }

  /// Stops audio and closes the WAV; returns the recording with its screenshots listed.
  private func stop() -> Recording? {
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    let duration = writer?.close()
    writer = nil
    if let focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(focusObserver) }
    focusObserver = nil
    Events.add(recording?.folder, "audio.summary", health.summary().merging([
      "seconds": duration ?? 0, "wavBytes": recording.map { Events.bytes($0.audio) } ?? 0,
    ]) { $1 })
    unregisterHotKey(3, &escapeHotKey)
    unregisterPillKeys()
    pill.orderOut(nil)
    defer { recording = nil }
    guard var recording else { return nil }
    cutSounds(recording)
    // A clip that could not be cut is dropped rather than sent as a missing file.
    model.shots.removeAll { Screenshot.isSound($0) && !FileManager.default.fileExists(atPath: $0.path) }
    recording.meta.images = model.shots.map(\.lastPathComponent)
    recording.meta.duration = duration
    return recording
  }

  /// Cancelling keeps the files, marked cancelled, so a stray Escape can still be recovered.
  func cancel(via: String = "the X button") {
    Events.add(recording?.folder, "cancel", ["via": via, "clip": "\(model.clip)"])
    guard endDictation(shouldSend: false) else { return }
    NSSound(named: "Bottle")?.play()
    history.refresh()
    Toast.show("Canceled, saved to Dictations", action: ("Recover", { history.showMenu() }))
  }

  func finish() {
    Events.add(recording?.folder, "send.pressed", [
      "clip": "\(model.clip)", "capturing": screenshot.isCapturing,
    ])
    if endDictation(shouldSend: true) { NSSound(named: "Pop")?.play() }
  }

  @discardableResult
  private func endDictation(shouldSend: Bool) -> Bool {
    guard var recording = stop() else { return false }
    let lookup = desktopLookup
    desktopLookup = nil
    if lookup == nil { pinVoiceTarget(on: &recording) }
    if screenshot.isCapturing || screenshot.isRecordingClip {
      // Keep Dictations from sending a partial recording while its attachments are being saved.
      try? recording.save()
      pendingCaptures[recording.folder] = (screenshot, lookup, shouldSend)
      stopCapture()
      finishPendingCapture(for: recording.folder)
    } else {
      complete(recording, lookup: lookup, shouldSend: shouldSend)
    }
    return true
  }

  private func pinVoiceTarget(on recording: inout Recording) {
    do { recording.meta.target = try resolveTarget(for: .voice) }
    catch { recording.meta.targetError = error.localizedDescription }
  }

  private func complete(_ recording: Recording, lookup: DesktopLookup?, shouldSend: Bool) {
    var recording = recording
    if shouldSend {
      recording.meta.status = .recorded
      try? recording.save()
      deliver(recording, desktopLookup: lookup)
    } else if let lookup {
      let folder = recording.folder
      try? recording.save()
      deliveryQueue.async {
        guard var saved = Store.load(folder) else { return }
        pinTarget(lookup, on: &saved)
        saved.meta.status = .cancelled
        try? saved.save()
        DispatchQueue.main.async { history.refresh() }
      }
    } else {
      recording.meta.status = .cancelled
      try? recording.save()
      history.refresh()
    }
  }

  private func finishPendingCapture(for folder: URL) {
    guard let pending = pendingCaptures[folder], !pending.capture.isCapturing else { return }
    guard var saved = Store.load(folder) else {
      pendingCaptures.removeValue(forKey: folder)
      return
    }
    if pending.capture.isRecordingClip {
      guard pending.shouldSend, T3.usesLocalServer, let target = saved.meta.target,
        !Desktop.isAddress(target), let clip = pending.capture.preparingClip else { return }
      saved.meta.localClip = clip
      saved.meta.images.append(clip.filename)
    }
    pendingCaptures.removeValue(forKey: folder)
    complete(saved, lookup: pending.lookup, shouldSend: pending.shouldSend)
  }

  private func captured(_ file: URL?, for folder: URL) {
    if recording?.folder == folder {
      if let file {
        model.shots.append(file)
        recording?.meta.images = model.shots.map(\.lastPathComponent)
        try? recording?.save()
      }
      resizePill()
      return
    }
    guard pendingCaptures[folder] != nil else {
      if let file {
        deliveryQueue.async {
          guard var saved = Store.load(folder), saved.meta.localClip?.filename == file.lastPathComponent else { return }
          saved.meta.localClip?.compressionFinished = true
          try? saved.save()
        }
      }
      return
    }
    if let file, var saved = Store.load(folder) {
      saved.meta.images.append(file.lastPathComponent)
      try? saved.save()
    }
    finishPendingCapture(for: folder)
  }

  private func capture(clip: Bool) {
    guard let folder = recording?.folder else { return }
    if clip {
      // The pill stays up while the screen records; the button turns red and stops it.
      Events.add(folder, "button.clip", ["clip": "\(model.clip)"])
      if screenshot.isRecordingClip { return stopClip() }
      model.clip = .recording
      screenshot.startClip(into: folder, onPreparing: { [self] in
        finishPendingCapture(for: folder)
      }) { [self] file in
        if recording?.folder == folder { model.clip = .none }
        captured(file, for: folder)
      }
      return
    }
    Events.add(folder, "button.screenshot", ["capturing": screenshot.isCapturing])
    guard !screenshot.isCapturing else { return }
    // Escape belongs to the screenshot picker while it is open.
    unregisterHotKey(3, &escapeHotKey)
    pill.orderOut(nil)
    screenshot.capture(into: folder) { [self] file in
      captured(file, for: folder)
      guard recording?.folder == folder else { return }
      registerEscape()
      showPill()
    }
  }

  /// Audio clips: stretches of the one voice recording, marked by sample position and cut out
  /// when recording stops. `soundStart` is set while one is open.
  private var sounds: [(file: URL, from: Int, to: Int?)] = []

  private func toggleSound() {
    guard let folder = recording?.folder, let writer else { return }
    let at = writer.position
    if let open = sounds.indices.last, sounds[open].to == nil {
      sounds[open].to = at
      model.sound = false
      Events.add(folder, "sound.stop", ["file": sounds[open].file.lastPathComponent, "second": Double(at) / Double(WAVWriter.sampleRate)])
      return
    }
    let file = Screenshot.nextFile(in: folder, prefix: "sound", ext: "wav", reserved: sounds.map(\.file))
    sounds.append((file, at, nil))
    model.sound = true
    model.shots.append(file)
    recording?.meta.images = model.shots.map(\.lastPathComponent)
    try? recording?.save()
    Events.add(folder, "sound.start", ["file": file.lastPathComponent, "second": Double(at) / Double(WAVWriter.sampleRate)])
    resizePill()
  }

  /// After the WAV is closed: writes each marked stretch; one still open runs to the end.
  private func cutSounds(_ recording: Recording) {
    for sound in sounds {
      do {
        try WAVWriter.cut(recording.audio, from: sound.from, to: sound.to ?? Int.max / 4, into: sound.file)
        Events.add(recording.folder, "sound.saved", ["file": sound.file.lastPathComponent, "bytes": Events.bytes(sound.file)])
      } catch {
        Events.add(recording.folder, "sound.failed", ["file": sound.file.lastPathComponent, "error": "\(error)"])
      }
    }
    sounds = []
  }

  /// Stopping shows at once; saving the smaller copy takes a few seconds more.
  private func stopClip() {
    Events.add(recording?.folder, "clip.stop", ["clip": "\(model.clip)"])
    guard model.clip == .recording else { return }
    model.clip = .saving
    screenshot.stopClip()
  }

  private func stopCapture() {
    // A second interrupt can lose the clip while screencapture is finalizing it.
    if model.clip == .recording { stopClip() }
    screenshot.stopPicker()
  }

  private func removeShot(_ file: URL) {
    if let index = sounds.firstIndex(where: { $0.file == file }) {
      if sounds[index].to == nil { model.sound = false }
      sounds.remove(at: index)
    }
    model.shots.removeAll { $0 == file }
    try? FileManager.default.removeItem(at: file)
    recording?.meta.images = model.shots.map(\.lastPathComponent)
    try? recording?.save()
    resizePill()
  }

  private func showPill() {
    resizePill()
    pill.orderFrontRegardless()
  }

  /// Keeps the pill's bottom edge in place as thumbnails or an error grow it upward.
  private func resizePill() {
    DispatchQueue.main.async { [self] in
      let size = hostingView?.fittingSize ?? pill.frame.size
      let area = activeScreen().visibleFrame
      pill.setFrame(
        NSRect(
          x: area.midX - size.width / 2, y: area.minY + 40, width: size.width,
          height: size.height),
        display: true)
    }
  }
}

// MARK: Main

// `t3-quick-send diagnose <file>` writes what screen capture sees, for troubleshooting. Launch it
// with `open -n -g "T3 Quick Send.app" --args diagnose <file>` so it runs with the app's own
// permissions, not the terminal's.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "diagnose" {
  var lines = ["screenCaptureAccess=\(CGPreflightScreenCaptureAccess())"]
  lines.append("frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "none")")
  for (i, screen) in NSScreen.screens.enumerated() {
    let image = Screenshot.snapshot(of: screen)
    lines.append(
      "screen\(i)=\(Int(screen.frame.width))x\(Int(screen.frame.height)) snapshot=\(image.map { "\($0.width)x\($0.height)" } ?? "nil") blank=\(image.map(Screenshot.looksBlank) ?? true)")
  }
  try? lines.joined(separator: "\n").write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
  exit(0)
}

// `T3 Quick Send transcribe <wav>` prints a transcript with the configured engine and exits,
// so engines can be tested without the live app sending or toasting anything.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "transcribe" {
  do {
    let result = try Speech.transcribe(URL(fileURLWithPath: CommandLine.arguments[2]))
    print("[\(result.engine)\(result.fallback ? ", fallback" : "")] \(result.text)")
    exit(0)
  } catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
  }
}

Log.start()
// A crash report written since the last launch goes into the log and into the trail of any
// recording the crash cut off.
let launchMarker = Config.current.dataURL.appendingPathComponent("last-launch")
let lastLaunch = (try? launchMarker.resourceValues(forKeys: [.contentModificationDateKey]))?
  .contentModificationDate ?? .distantPast
try? FileManager.default.createDirectory(at: Config.current.dataURL, withIntermediateDirectories: true)
try? Data().write(to: launchMarker)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Store.purge()
// Hourly too, since the app runs for weeks and clips should go after three days.
Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in Store.purge() }
let recovered = Store.recoverInterrupted()
// macOS can take half a minute to write the report, after the app has already relaunched.
func reportCrash() {
  guard let crash = Log.crashSince(lastLaunch, skipping: Log.reported) else { return }
  log("the previous run crashed:\n\(crash.summary)")
  for recording in recovered { Events.add(recording.folder, "crashed", ["report": crash.summary]) }
}
reportCrash()
DispatchQueue.main.asyncAfter(deadline: .now() + 90) { reportCrash() }
let textBox = TextBox()
let voice = Voice()
let history = History()
listenForUsageBar()
if !recovered.isEmpty {
  Toast.show(
    "Recovered \(recovered.count) interrupted recording\(recovered.count == 1 ? "" : "s").\nRetry from Dictations in the usage bar.",
    isError: true)
}

installHotKeyHandler()
let textKey = registerHotKey(1, key: kVK_Space, modifiers: controlKey | shiftKey) {
  textBox.toggle()
}
let voiceKey = registerHotKey(2, key: kVK_Space, modifiers: controlKey) { voice.toggle() }
guard textKey != nil || voiceKey != nil else {
  log("no hotkey could be registered; exiting")
  exit(1)
}
log(
  "listening: text Control+Shift+Space \(textKey == nil ? "TAKEN" : "ok"), voice Control+Space \(voiceKey == nil ? "TAKEN" : "ok")"
)
app.run()
