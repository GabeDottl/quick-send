import AppKit

/// Screenshot by freezing the screen first, like macOS's own shortcut: the display under the
/// pointer is captured the moment the camera is pressed, shown still in a topmost window, and
/// the area is dragged on that picture. The overlay takes keyboard and mouse focus, so the app
/// behind it (a game, say) receives nothing; focus goes back to that app afterwards.
/// Drag an area, click once for the whole screen, Escape cancels.
final class Screenshot {
  private var overlay: NSWindow?
  private var previousApp: NSRunningApplication?
  private var crosshair: Process?
  var isCapturing: Bool { overlay != nil || crosshair != nil }

  func capture(into folder: URL, completion: @escaping (URL?) -> Void) {
    guard !isCapturing else { return }
    guard Config.current.screenshotMode == "freeze" else { return crosshair(into: folder, completion) }
    let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
      ?? NSScreen.main!
    guard let frozen = Self.snapshot(of: screen) else {
      log("could not capture the screen; is Screen Recording allowed?")
      return completion(nil)
    }
    previousApp = NSWorkspace.shared.frontmostApplication
    let window = OverlayWindow(
      contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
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
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
  }

  func stop() {
    crosshair?.terminate()
    (overlay?.contentView as? FreezeView)?.finish?(nil)
  }

  /// macOS's own selection (`screencapture -i`): drag an area, Space for a window, Escape
  /// cancels. It works over full-screen apps and needs no overlay of ours.
  private func crosshair(into folder: URL, _ completion: @escaping (URL?) -> Void) {
    let file = Self.nextFile(in: folder)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-i", "-x", file.path]
    process.terminationHandler = { _ in
      DispatchQueue.main.async {
        self.crosshair = nil
        completion(FileManager.default.fileExists(atPath: file.path) ? file : nil)
      }
    }
    do {
      try process.run()
      crosshair = process
    } catch {
      log("screencapture did not start: \(error)")
      completion(nil)
    }
  }

  static func nextFile(in folder: URL) -> URL {
    var index = 1
    var file = folder.appendingPathComponent("shot-1.png")
    while FileManager.default.fileExists(atPath: file.path) {
      index += 1
      file = folder.appendingPathComponent("shot-\(index).png")
    }
    return file
  }

  private func close() {
    overlay?.orderOut(nil)
    overlay = nil
    if let app = previousApp, app != NSRunningApplication.current { app.activate() }
    previousApp = nil
  }

  /// The display's pixels right now, via `screencapture -x -D n` (no sound, no UI).
  static func snapshot(of screen: NSScreen) -> CGImage? {
    let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &displays, &count)
    let index = (displays.firstIndex { $0 == id } ?? 0) + 1
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("quick-send-freeze-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    guard (try? run("/usr/sbin/screencapture", ["-x", "-D", "\(index)", file.path])) != nil,
      let source = CGImageSourceCreateWithURL(file as CFURL, nil)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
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

private final class OverlayWindow: NSWindow {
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
