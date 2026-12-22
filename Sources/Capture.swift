import AVFoundation
import AppKit
import Carbon.HIToolbox

/// Screenshot by freezing the screen first, like macOS's own shortcut: the display under the
/// pointer is captured the moment the camera is pressed, shown still in a topmost window, and
/// the area is dragged on that picture (screenshotMode "freeze"). The default is macOS's own
/// crosshair. Drag an area, click once for the whole screen; Escape or 30 s cancels.
final class Screenshot {
  private var overlay: NSWindow?
  /// macOS's own picker or recording, while it runs.
  private var picker: Process?
  var isCapturing: Bool { overlay != nil || picker != nil }

  /// A screen recording in progress; screenshots can still be taken while it runs.
  private var clip: Process?
  private var clipStopRequested = false
  private(set) var preparingClip: LocalClip?
  var isRecordingClip: Bool { clip != nil }

  /// Records the display under the pointer until `stopClip`, with no UI of its own, so the pill
  /// stays up and another screen recorder can run at the same time. No sound: the voice
  /// recording keeps the mic.
  func startClip(into folder: URL, onPreparing: (() -> Void)? = nil, completion: @escaping (URL?) -> Void) {
    guard clip == nil else { return }
    clipStopRequested = false
    let file = Self.nextFile(in: folder, prefix: "clip", ext: "mov")
    let display = Self.displayIndex(of: activeScreen())
    let started = Date()
    Events.add(folder, "clip.start", [
      "file": file.lastPathComponent, "display": display,
      "screenRecordingAllowed": CGPreflightScreenCaptureAccess(),
    ])
    clip = launch(["-v", "-x", "-D", "\(display)"], file: file) { [weak self] saved in
      Events.add(folder, "clip.saved", [
        "file": file.lastPathComponent, "saved": saved != nil, "bytes": Events.bytes(file),
        "seconds": Date().timeIntervalSince(started),
      ])
      guard let file = saved else {
        self?.clip = nil
        return completion(nil)
      }
      // The native recorder has closed the file. Readers can open it before encoding finishes.
      let capture = self
      let bytes = Events.bytes(file)
      if bytes > 0 {
        capture?.preparingClip = LocalClip(filename: file.lastPathComponent, bytes: Int64(bytes))
        onPreparing?()
      }
      // Keep the capture alive until the main-actor completion, even if its message went out.
      Task { @MainActor in
        await Self.shrink(file)
        capture?.preparingClip = nil
        capture?.clip = nil
        completion(file)
      }
    }
  }

  /// Interrupting saves the clip; its completion then runs with the file.
  func stopClip() {
    guard !clipStopRequested, let clip, clip.isRunning else { return }
    // A second SIGINT can interrupt the native recorder while it is closing the movie.
    clipStopRequested = true
    log("stopping the screen recording (pid \(clip.processIdentifier))")
    clip.interrupt()
  }

  func capture(into folder: URL, completion: @escaping (URL?) -> Void) {
    guard !isCapturing else { return }
    let allowed = CGPreflightScreenCaptureAccess()
    Events.add(folder, "screenshot.start", [
      "mode": Config.current.screenshotMode, "display": Self.displayIndex(of: activeScreen()),
      "screenRecordingAllowed": allowed,
      "frontmost": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none",
    ])
    let completion = { (file: URL?) in
      Events.add(folder, "screenshot.end", [
        "file": file?.lastPathComponent ?? "none (cancelled)", "bytes": file.map(Events.bytes) ?? 0,
      ])
      completion(file)
    }
    guard Config.current.screenshotMode == "freeze" else { return crosshair(into: folder, completion) }
    // Every way the freeze can fail falls back to macOS's own crosshair, never a stuck overlay.
    guard allowed else {
      Events.add(folder, "screenshot.fallback", ["reason": "no Screen Recording permission"])
      CGRequestScreenCaptureAccess()
      return crosshair(into: folder, completion)
    }
    let screen = activeScreen()
    guard let frozen = Self.snapshot(of: screen), !Self.looksBlank(frozen) else {
      Events.add(folder, "screenshot.fallback", ["reason": "snapshot blank or missing"])
      return crosshair(into: folder, completion)
    }
    // A non-activating panel takes the keyboard without activating this app, so macOS never
    // switches away from a full-screen app's Space.
    let window = OverlayPanel(
      contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    window.level = .screenSaver
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    window.isOpaque = true
    window.hasShadow = false
    let view = FreezeView(frame: NSRect(origin: .zero, size: screen.frame.size), image: frozen)
    view.finish = { [weak self] rect in
      guard let self else { return }
      let file = rect.flatMap { Self.save(frozen, crop: $0, pointSize: screen.frame.size, into: folder) }
      self.close()
      completion(file)
    }
    window.contentView = view
    window.setFrame(screen.frame, display: true)
    overlay = window
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
    // Escape as a system hotkey works even if the panel never gets key events.
    escape = registerHotKey(4, key: kVK_Escape, modifiers: 0) { [weak self] in self?.stopPicker() }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) { [weak self, weak window] in
      guard let self, let window, self.overlay === window else { return }
      Events.add(folder, "screenshot.timeout", ["seconds": Self.timeout])
      self.stopPicker()
    }
  }

  static let timeout: TimeInterval = 30
  private var escape: EventHotKeyRef?

  /// The whole display under the pointer, at once: no selection, so it works when a game holds
  /// the mouse.
  func captureScreen(into folder: URL, completion: @escaping (URL?) -> Void) {
    guard !isCapturing else { return }
    let display = Self.displayIndex(of: activeScreen())
    Events.add(folder, "screenshot.start", [
      "mode": "whole display (keyboard)", "display": display,
      "screenRecordingAllowed": CGPreflightScreenCaptureAccess(),
      "frontmost": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none",
    ])
    picker = launch(["-x", "-D", "\(display)"], file: Self.nextFile(in: folder)) { [weak self] file in
      self?.picker = nil
      Events.add(folder, "screenshot.end", ["file": file?.lastPathComponent ?? "none", "bytes": file.map(Events.bytes) ?? 0])
      completion(file)
    }
  }

  /// Closes the picker or overlay and stops a clip, saving what it recorded.
  func stop() {
    stopClip()
    stopPicker()
  }

  func stopPicker() {
    picker?.interrupt()
    (overlay?.contentView as? FreezeView)?.finish?(nil)
  }

  /// macOS's own selection (`screencapture -i`): drag an area, Space for a window, Escape
  /// cancels. It works over full-screen apps and needs no overlay of ours.
  private func crosshair(into folder: URL, _ completion: @escaping (URL?) -> Void) {
    picker = launch(["-i", "-x"], file: Self.nextFile(in: folder)) { [weak self] file in
      self?.picker = nil
      completion(file)
    }
  }

  /// Runs `screencapture`; `completion` gets the file on the main queue once it exits.
  private func launch(_ arguments: [String], file: URL, _ completion: @escaping (URL?) -> Void)
    -> Process?
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = arguments + [file.path]
    process.terminationHandler = { _ in
      DispatchQueue.main.async {
        completion(FileManager.default.fileExists(atPath: file.path) ? file : nil)
      }
    }
    do {
      try process.run()
      return process
    } catch {
      log("screencapture did not start: \(error)")
      completion(nil)
      return nil
    }
  }

  /// `reserved`: names taken but not yet on disk (audio clips are written when recording stops).
  static func nextFile(in folder: URL, prefix: String = "shot", ext: String = "png", reserved: [URL] = [])
    -> URL
  {
    var index = 1
    var file = folder.appendingPathComponent("\(prefix)-1.\(ext)")
    while FileManager.default.fileExists(atPath: file.path) || reserved.contains(file) {
      index += 1
      file = folder.appendingPathComponent("\(prefix)-\(index).\(ext)")
    }
    return file
  }

  static func isClip(_ file: URL) -> Bool { file.pathExtension == "mov" }

  /// An audio clip cut from the voice recording (sound-N.wav); the recording itself is audio.wav.
  static func isSound(_ file: URL) -> Bool { file.pathExtension == "wav" }

  /// Re-encodes a clip in place at 1280 wide and `clipBitrate` (2 Mbit/s by default): a
  /// Retina recording runs about 10 Mbit/s, and Apple's presets keep that on game motion.
  /// On failure the original stays.
  @MainActor static func shrink(_ file: URL) async {
    let folder = file.deletingLastPathComponent()
    let small = file.deletingPathExtension().appendingPathExtension("small.mov")
    let before = Events.bytes(file)
    let bitrate = Config.current.clipBitrate
    let started = Date()
    Events.add(folder, "shrink.start", ["file": file.lastPathComponent, "bytes": before, "bitrate": bitrate])
    do {
      let size = try await reencode(file, to: small, width: 1280, bitrate: bitrate)
      // Both paths share a directory. Atomic replacement keeps the advertised path readable.
      guard rename(small.path, file.path) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      Events.add(folder, "shrink.end", [
        "bytesBefore": before, "bytesAfter": Events.bytes(file), "ms": Events.ms(since: started),
        "width": Int(size.width), "height": Int(size.height), "bitrate": bitrate,
      ])
    } catch {
      Events.add(folder, "shrink.failed", ["error": "\(error)", "ms": Events.ms(since: started)])
      try? FileManager.default.removeItem(at: small)
    }
  }

  /// H.264 at `bitrate`, scaled to at most `width` with the aspect kept; returns the new size.
  static func reencode(_ source: URL, to output: URL, width: CGFloat, bitrate: Int) async throws
    -> CGSize
  {
    let asset = AVURLAsset(url: source)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw Failure("no video track in \(source.lastPathComponent)")
    }
    let natural = try await track.load(.naturalSize)
    let scale = min(1, width / natural.width)
    // H.264 wants even dimensions.
    let size = CGSize(
      width: (natural.width * scale / 2).rounded() * 2, height: (natural.height * scale / 2).rounded() * 2)
    let reader = try AVAssetReader(asset: asset)
    let frames = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(frames)
    try? FileManager.default.removeItem(at: output)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    let input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width,
        AVVideoHeightKey: size.height, AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: bitrate, AVVideoMaxKeyFrameIntervalDurationKey: 2,
        ],
      ])
    input.transform = try await track.load(.preferredTransform)
    input.expectsMediaDataInRealTime = false
    writer.add(input)
    guard reader.startReading(), writer.startWriting() else {
      throw reader.error ?? writer.error ?? Failure("could not start re-encoding")
    }
    let queue = DispatchQueue(label: "quick-send.reencode")
    var started = false
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      input.requestMediaDataWhenReady(on: queue) {
        while input.isReadyForMoreMediaData {
          guard let buffer = frames.copyNextSampleBuffer() else {
            input.markAsFinished()
            return done.resume()
          }
          if !started {
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(buffer))
            started = true
          }
          input.append(buffer)
        }
      }
    }
    await writer.finishWriting()
    guard writer.status == .completed, reader.status == .completed else {
      throw writer.error ?? reader.error ?? Failure("re-encoding stopped early")
    }
    return size
  }


  /// Still frames for models that cannot watch video: one every 5 s, at most 8 spread over
  /// longer clips, written beside the clip as clip-N-at-1m05s.jpg.
  static func frames(of clip: URL) -> [URL] {
    let asset = AVURLAsset(url: clip)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 1280, height: 1280)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
    let duration = asset.duration.seconds
    guard duration.isFinite, duration > 0 else { return [] }
    let step = max(5, duration / 8)
    let base = clip.deletingPathExtension().lastPathComponent
    defer { Events.add(clip.deletingLastPathComponent(), "frames", ["clip": clip.lastPathComponent, "seconds": duration]) }
    return stride(from: 0, to: duration, by: step).compactMap { second in
      guard let image = try? generator.copyCGImage(
        at: CMTime(seconds: second, preferredTimescale: 600), actualTime: nil)
      else { return nil }
      let name = String(format: "%@-at-%dm%02ds.jpg", base, Int(second) / 60, Int(second) % 60)
      let file = clip.deletingLastPathComponent().appendingPathComponent(name)
      let jpeg = NSBitmapImageRep(cgImage: image).representation(
        using: .jpeg, properties: [.compressionFactor: 0.7])
      return (try? jpeg?.write(to: file)) != nil ? file : nil
    }
  }

  /// T3 refuses images over 10 MiB. A game screenshot as PNG can pass 15 MB, so an oversized
  /// one goes as a JPEG beside it (shot-1.jpg), scaled down until it fits. The PNG stays.
  static let imageLimit = 10 * 1024 * 1024

  static func fitForUpload(_ file: URL, limit: Int = imageLimit) -> (file: URL, mimeType: String) {
    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    guard size > limit, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return (file, "image/png") }
    let jpg = file.deletingPathExtension().appendingPathExtension("jpg")
    var width = image.width
    while width >= 640 {
      let scaled = width == image.width ? image : resized(image, width: width)
      if let scaled, let data = NSBitmapImageRep(cgImage: scaled).representation(
        using: .jpeg, properties: [.compressionFactor: 0.85]),
        data.count <= limit, (try? data.write(to: jpg)) != nil
      {
        Events.add(file.deletingLastPathComponent(), "image.fit", [
          "file": file.lastPathComponent, "bytesBefore": size, "bytesAfter": data.count, "width": width,
        ])
        return (jpg, "image/jpeg")
      }
      width = width * 3 / 4
    }
    return (file, "image/png")
  }

  private static func resized(_ image: CGImage, width: Int) -> CGImage? {
    let height = image.height * width / image.width
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }

  /// The first frame of a clip, or the image itself, for thumbnails.
  static func preview(_ file: URL) -> NSImage? {
    guard isClip(file) else { return NSImage(contentsOf: file) }
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
    generator.appliesPreferredTrackTransform = true
    guard let frame = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
    return NSImage(cgImage: frame, size: .zero)
  }

  private func close() {
    unregisterHotKey(4, &escape)
    overlay?.orderOut(nil)
    overlay = nil
  }

  /// True when an image is (nearly) one flat colour: what a capture without Screen Recording
  /// permission, or of a protected surface, comes back as. Samples a grid of pixels.
  static func looksBlank(_ image: CGImage) -> Bool {
    guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return true }
    let perPixel = image.bitsPerPixel / 8
    guard perPixel >= 3 else { return true }
    var low = [255, 255, 255], high = [0, 0, 0]
    for row in stride(from: 0, to: image.height, by: max(1, image.height / 24)) {
      for col in stride(from: 0, to: image.width, by: max(1, image.width / 24)) {
        let offset = row * image.bytesPerRow + col * perPixel
        for channel in 0..<3 {
          let value = Int(bytes[offset + channel])
          low[channel] = min(low[channel], value)
          high[channel] = max(high[channel], value)
        }
      }
    }
    return (0..<3).allSatisfy { high[$0] - low[$0] < 8 }
  }

  /// The screen's number for `screencapture -D`, counted from 1.
  static func displayIndex(of screen: NSScreen) -> Int {
    let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &displays, &count)
    return (displays.firstIndex { $0 == id } ?? 0) + 1
  }

  /// The display's pixels right now, via `screencapture -x -D n` (no sound, no UI).
  static func snapshot(of screen: NSScreen) -> CGImage? {
    let index = displayIndex(of: screen)
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("quick-send-freeze-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    // Read the bytes before the file is deleted: CGImageSource decodes lazily, and an image
    // whose file is gone draws as nothing (the overlay then showed a flat gray screen).
    guard (try? run("/usr/sbin/screencapture", ["-x", "-D", "\(index)", file.path])) != nil,
      let data = try? Data(contentsOf: file),
      let source = CGImageSourceCreateWithData(data as CFData, nil)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(
      source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  }

  /// Crops `rect` (view points, origin bottom-left) out of the frozen pixels and saves shot-N.png.
  static func save(_ image: CGImage, crop rect: NSRect, pointSize: NSSize, into folder: URL) -> URL? {
    let scale = CGFloat(image.width) / pointSize.width
    let pixels = CGRect(
      x: rect.minX * scale, y: (pointSize.height - rect.maxY) * scale,
      width: rect.width * scale, height: rect.height * scale
    ).integral
    guard let cropped = image.cropping(to: pixels) else { return nil }
    let file = nextFile(in: folder)
    let data = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
    return (try? data?.write(to: file)) != nil ? file : nil
  }
}

private final class OverlayPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

/// The frozen screen, dimmed except for the area being dragged.
private final class FreezeView: NSView {
  let image: CGImage
  var finish: ((NSRect?) -> Void)?
  private var start: NSPoint?
  private var selection: NSRect?

  init(frame: NSRect, image: CGImage) {
    self.image = image
    super.init(frame: frame)
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.draw(image, in: bounds)
    context.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
    guard let selection else { return context.fill(bounds) }
    context.addRect(bounds)
    context.addRect(selection)
    context.fillPath(using: .evenOdd)
    context.setStrokeColor(NSColor.white.cgColor)
    context.setLineWidth(1)
    context.stroke(selection.insetBy(dx: 0.5, dy: 0.5))
  }

  override func mouseDown(with event: NSEvent) {
    start = convert(event.locationInWindow, from: nil)
    selection = nil
  }

  override func mouseDragged(with event: NSEvent) {
    guard let start else { return }
    let point = convert(event.locationInWindow, from: nil)
    selection = NSRect(
      x: min(start.x, point.x), y: min(start.y, point.y),
      width: abs(point.x - start.x), height: abs(point.y - start.y))
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    // A click without a drag takes the whole screen.
    guard let selection, selection.width > 3, selection.height > 3 else { return done(bounds) }
    done(selection)
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { done(nil) }  // Escape
  }

  private func done(_ rect: NSRect?) {
    let finish = self.finish
    self.finish = nil
    finish?(rect)
  }
}

func activeScreen() -> NSScreen {
  let mouse = NSEvent.mouseLocation
  return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
}
