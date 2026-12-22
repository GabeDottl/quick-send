import AVFoundation
// Scenario tests for the recording store and speech engines. Run: tests/run.sh
import AppKit
import Foundation

var failures = 0
func check(_ condition: Bool, _ label: String, file: StaticString = #file, line: UInt = #line) {
  if condition {
    print("  ok    \(label)")
  } else {
    failures += 1
    print("  FAIL  \(label)  (\(file):\(line))")
  }
}

func wavSizes(_ url: URL) -> (riff: UInt32, data: UInt32, fileBytes: Int) {
  let data = try! Data(contentsOf: url)
  func u32(_ offset: Int) -> UInt32 {
    data.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
  }
  return (u32(4), u32(40), data.count)
}

Config.file = FileManager.default.temporaryDirectory.appendingPathComponent("quick-send-tests-config-\(UUID().uuidString).json")
Config.current = Config()
Store.root = FileManager.default.temporaryDirectory
  .appendingPathComponent("quick-send-tests-\(UUID().uuidString)")
let samples = [Int16](repeating: 1000, count: 16_000)  // one second of audio
Vocabulary.folder = Store.root
Vocabulary.monologueDatabase = Store.root.appendingPathComponent("monologue/db.sqlite")

print("Scenario: a recording that closes normally")
var normal = try Store.create(status: .recording, kind: .voice)
let writer = try WAVWriter(normal.audio)
samples.withUnsafeBufferPointer { writer.append($0) }
let seconds = writer.close()
check(seconds == 1, "0. close reports the length in seconds (\(seconds))")
var sizes = wavSizes(normal.audio)
check(sizes.data == 32_000, "1. data chunk size counts every sample byte (\(sizes.data))")
check(sizes.riff == 36 + 32_000, "2. RIFF size matches the data")
normal.meta.status = .recorded
try normal.save()
check(normal.retryStep == .transcribe, "3. a recorded, untranscribed message retries transcription")

print("Scenario: the app is killed mid-recording")
let crashed = try Store.create(status: .recording, kind: .voice)
let crashWriter = try WAVWriter(crashed.audio)
samples.withUnsafeBufferPointer { crashWriter.append($0) }
// No close(): the header still says zero bytes, as after a kill -9. Add a torn half sample.
let handle = try FileHandle(forWritingTo: crashed.audio)
handle.seekToEndOfFile()
handle.write(Data([0x7F]))
try handle.close()
check(wavSizes(crashed.audio).data == 0, "4. before recovery the header is stale")
let recovered = Store.recoverInterrupted(except: normal.folder)
check(recovered.map(\.id) == [crashed.id], "5. recovery finds exactly the interrupted recording")
sizes = wavSizes(crashed.audio)
check(Store.load(crashed.folder)?.meta.duration == 1, "6a. recovery stores the length")
check(sizes.data == 32_000, "6. recovery rebuilds the data size and drops the torn byte (\(sizes.data))")
let reloaded = Store.load(crashed.folder)!
check(reloaded.meta.status == .recorded && reloaded.meta.recovered, "7. it is marked recorded and recovered")
check(reloaded.retryStep == .transcribe, "8. so it offers to retry transcription")
check(Store.recoverInterrupted().isEmpty, "9. a second launch recovers nothing new")

print("Scenario: failures keep everything and point retry at the failed step")
var failedSend = reloaded
failedSend.meta.transcript = "hello"
failedSend.meta.status = .failed
failedSend.meta.failedStep = .send
failedSend.meta.error = "could not reach T3"
try failedSend.save()
check(Store.load(failedSend.folder)?.retryStep == .send, "10. a failed send retries the send, not transcription")
check(failedSend.hasAudio, "11. the audio is still on disk after a failed send")
failedSend.meta.status = .sent
try failedSend.save()
check(Store.load(failedSend.folder)?.retryStep == nil, "12. a sent message has nothing to retry")
check(failedSend.hasAudio, "13. the audio is kept after a successful send too")

print("Scenario: cancel keeps the files, and a text message with only screenshots can send")
var cancelled = try Store.create(status: .recording, kind: .voice)
cancelled.meta.status = .cancelled
try cancelled.save()
check(cancelled.retryStep == .send, "14. a cancelled recording without audio can still be sent")
var text = try Store.create(status: .transcribed, kind: .text)
text.meta.transcript = "look"
text.meta.images = ["shot-1.png"]
try text.save()
check(Store.load(text.folder)?.meta.kind == "text", "15. kind survives a save and load")
check(Store.load(text.folder)?.retryStep == .send, "16. a transcribed text message retries the send")

print("Scenario: listing and retention")
let old = try Store.create(status: .sent, kind: .voice, at: Date().addingTimeInterval(-31 * 24 * 3600))
check(Store.all().first?.id == text.id, "17. newest first")
check(Store.all().contains { $0.id == old.id }, "18. a 31-day-old message is listed before the purge")
let fm0 = FileManager.default
Store.purge()
check(!FileManager.default.fileExists(atPath: old.folder.path), "19. purge deletes messages older than 30 days")
var clipped = try Store.create(status: .sent, kind: .voice, at: Date().addingTimeInterval(-4 * 24 * 3600))
clipped.meta.images = ["shot-1.png", "clip-1.mov"]
try clipped.save()
for name in clipped.meta.images { try Data([1]).write(to: clipped.folder.appendingPathComponent(name)) }
check(Store.all().count == 5, "20. purge keeps everything newer (\(Store.all().count) left)")
Store.purge()
check(!fm0.fileExists(atPath: clipped.folder.appendingPathComponent("clip-1.mov").path)
  && fm0.fileExists(atPath: clipped.folder.appendingPathComponent("shot-1.png").path)
  && Store.load(clipped.folder)?.meta.images == ["shot-1.png"],
  "20a. screen recordings go after 3 days; the message and its screenshots stay")

var linkedClip = try Store.create(status: .sent, kind: .voice, at: Date().addingTimeInterval(-4 * 24 * 3600))
linkedClip.meta.images = ["clip-1.mov"]
linkedClip.meta.localClip = LocalClip(filename: "clip-1.mov", bytes: 100_000)
try linkedClip.save()
try Data([1]).write(to: linkedClip.imageFiles[0])
Store.purge()
check(fm0.fileExists(atPath: linkedClip.imageFiles[0].path)
  && Store.load(linkedClip.folder)?.meta.localClip == linkedClip.meta.localClip,
  "A video referenced by local path stays available with the dictation")
check(T3.usesLocalServer, "The standard local T3 server may receive video paths")
Config.current.t3Origin = "http://127.0.0.1:47123"
check(!T3.usesLocalServer, "Alternate local ports may be tunnels and keep file uploads")
Config.current.t3Origin = Config().t3Origin

print("Scenario: speech engine selection and fallback")
let fm = FileManager.default
func script(_ name: String, _ body: String) -> String {
  let url = Store.root.appendingPathComponent(name)
  try! "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
  try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  return url.path
}
Config.current.appleSpeechHelper = script("apple.sh", #"echo '{"value":"from apple"}'"#)
Config.current.speechCommand = script("engine.sh", #"echo '{"value":"from command"}'"#)
let audio = normal.audio
check(Speech.selected == "deepgram", "21. Deepgram is the default engine")
Config.current.speechEngine = "command"
var result = try Speech.transcribe(audio)
check(result.text == "from command" && result.engine == "command" && !result.fallback,
  "22. the selected engine runs (\(result.engine): \(result.text))")
result = try Speech.transcribe(audio, engine: "apple")
check(result.engine == "apple" && !result.fallback, "23. a per-recording engine overrides the selection")
Config.current.speechCommand = script("broken.sh", "echo boom >&2; exit 3")
result = try Speech.transcribe(audio)
check(result.text == "from apple" && result.fallback, "24. a failing engine falls back to Apple")
var fellBack = try Store.create(status: .sent, kind: .voice)
try fm.copyItem(at: audio, to: fellBack.audio)
fellBack.meta.engine = result.engine
fellBack.meta.fallback = result.fallback
try fellBack.save()
check(Store.load(fellBack.folder)?.meta.engineLabel == "Apple (fallback)", "25. the card says Apple (fallback)")
check(fellBack.retryStep == .transcribe, "26. a sent fallback recording can be re-transcribed")

print("Scenario: Retry only transcribes; Send is a separate step")
Config.current.speechEngine = "command"
Config.current.speechCommand = script("engine2.sh", #"echo '{"value":"recovered words"}'"#)
Config.current.t3Origin = "http://127.0.0.1:9"  // any send attempt would fail here
var canceledVoice = try Store.create(status: .cancelled, kind: .voice)
try fm.copyItem(at: audio, to: canceledVoice.audio)
try canceledVoice.save()
check(canceledVoice.retryStep == .transcribe, "26a. a cancelled recording starts at Retry")
try canceledVoice.transcribe()
let afterRetry = Store.load(canceledVoice.folder)!
check(afterRetry.meta.status == .transcribed && afterRetry.meta.sentAt == nil && afterRetry.meta.error == nil,
  "26b. Retry transcribes and never sends (status \(afterRetry.meta.status))")
check(afterRetry.meta.transcript == "recovered words", "26c. the new transcript is saved for review")
check(afterRetry.retryStep == .send, "26d. the card then offers Send")
var failedAtSend = afterRetry
failedAtSend.meta.status = .failed
failedAtSend.meta.failedStep = .send
check(failedAtSend.retryStep == .send, "26e. a failed send goes straight to Send, no re-transcribe")

print("Scenario: the Deepgram key never reaches the log")
let secret = "dg-test-SECRET-\(UUID().uuidString)"
let fakeEnv = Store.root.appendingPathComponent("fake.env")
Config.current.deepgramKeyFile = fakeEnv.path
try "OTHER=1\nDEEPGRAM_API_KEY=\"\(secret)\"\n".write(to: fakeEnv, atomically: true, encoding: .utf8)
check(Speech.deepgramKey() == secret, "27. the key is read from the env file at runtime")
let logFile = Store.root.appendingPathComponent("stderr.log")
fm.createFile(atPath: logFile.path, contents: nil)
let savedErr = dup(2)
dup2(open(logFile.path, O_WRONLY), 2)
Config.current.speechEngine = "deepgram"
let keyed = try Store.create(status: .recorded, kind: .voice)
result = try Speech.transcribe(audio, events: keyed.folder)  // Deepgram rejects the fake key, so this falls back
fflush(stderr)
dup2(savedErr, 2)
let logged = try String(contentsOf: logFile, encoding: .utf8)
check(result.fallback && logged.contains("falling back"), "28. a rejected key falls back and is logged")
check(!logged.contains(secret), "29. the key does not appear in the log")
let keyedTrail = (try? String(contentsOf: keyed.folder.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? ""
check(!keyedTrail.isEmpty && !keyedTrail.contains(secret), "29a. nor in the recording's event trail")
check(keyedTrail.contains("\"engine.failed\"") && keyedTrail.contains("Deepgram returned 401"),
  "29b. the trail keeps the engine's full error, status code included")

print("Scenario: every recording keeps a debug trail")
Config.current.speechEngine = "command"
Config.current.speechCommand = script("said.sh", #"echo '{"value":"the secret plan is pineapple"}'"#)
var traced = try Store.create(status: .recorded, kind: .voice)
try fm.copyItem(at: audio, to: traced.audio)
try traced.transcribe()
let trail = try String(contentsOf: traced.folder.appendingPathComponent("events.jsonl"), encoding: .utf8)
let events = trail.split(separator: "\n").compactMap {
  try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
}
let names = events.compactMap { $0["event"] as? String }
check(names == ["dictionary", "engine.start", "engine.end", "dictionary.applied"],
  "29c. transcription leaves its steps in events.jsonl, in order (\(names))")
check(events.allSatisfy { $0["build"] as? String == Events.build && $0["t"] is String },
  "29d. every event carries the build and a timestamp")
check((events.first { $0["event"] as? String == "engine.end" }?["ms"]) is Int,
  "29e. engine calls record their latency")
check(!trail.contains("pineapple") && traced.meta.transcript?.contains("pineapple") == true,
  "29f. the transcript stays in meta.json, never in the trail")
let debug = Events.debugInfo(traced)
check(debug.contains("meta.json:") && debug.contains("pineapple") && debug.contains("\"engine.end\"")
  && debug.contains(traced.folder.path), "29g. Copy debug info bundles the folder, meta and trail")
let report = Store.root.appendingPathComponent("t3-quick-send-test.ips")
try (#"{"app_name":"t3-quick-send"}"# + "\n" + #"""
  {"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"asi":{"libsystem_c.dylib":["Must only be used from the main thread"]},
   "faultingThread":0,"usedImages":[{"name":"AppKit"},{"name":"t3-quick-send"}],
   "threads":[{"frames":[{"imageIndex":0,"symbol":"-[NSWindow _doOrderWindow:]"},{"imageIndex":1,"symbol":"Voice.stop()"}]}]}
  """#).write(to: report, atomically: true, encoding: .utf8)
let crash = Log.summary(of: report)
check(crash.contains("EXC_BREAKPOINT") && crash.contains("Must only be used from the main thread")
  && crash.contains("t3-quick-send Voice.stop()"), "29h. a crash report is summarised with its message and frames")
try? fm.removeItem(at: Config.file)

print("Scenario: one vocabulary, synced from Monologue")
try fm.createDirectory(at: Vocabulary.monologueDatabase.deletingLastPathComponent(), withIntermediateDirectories: true)
try run("/usr/bin/sqlite3", [Vocabulary.monologueDatabase.path, """
  create table dictionaryWords (id text primary key, text text not null, replacement text, type text not null, timestamp real not null);
  insert into dictionaryWords values ('1','Zorbium',null,'manual',1), ('2','zor bee um','Zorbium','manual',2),
    ('3','Muse',null,'manual',3), ('4','glimmer box','GlimmerBox','manual',4), ('5','Blue Harbor',null,'manual',5);
  """])
let before = try Data(contentsOf: Vocabulary.monologueDatabase)
let beforeDate = try Vocabulary.monologueDatabase.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
var vocab = Vocabulary.current()
check(vocab.contains { $0.text == "zor bee um" && $0.replacement == "Zorbium" }, "30. Monologue's replacements are read")
check(vocab.contains { $0.text == "Quick Send" }, "31. Quick Send's own entries merge in (\(vocab.count) total)")
check(fm.fileExists(atPath: Vocabulary.mergedFile.path), "32. the merged dictionary.json is written")
let afterDate = try Vocabulary.monologueDatabase.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
check(try Data(contentsOf: Vocabulary.monologueDatabase) == before && afterDate == beforeDate,
  "33. Monologue's database is unchanged")
let fixedText = Vocabulary.apply("check zor bee um in the blue harbor build, glimmer box, muse, zorbiumish", vocab)
check(fixedText == "check Zorbium in the Blue Harbor build, GlimmerBox, muse, zorbiumish",
  "34. replacements and casing apply to whole words only (\(fixedText))")
try run("/usr/bin/sqlite3", [Vocabulary.monologueDatabase.path,
  "insert into dictionaryWords values ('6','grok bot','Grokbot','manual',6)"])
try fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: Vocabulary.monologueDatabase.path)
vocab = Vocabulary.current()
check(vocab.contains { $0.text == "grok bot" }, "35. a change in Monologue is picked up on the next transcription")
let many = (0..<500).map { Vocabulary.Entry(text: "Term\($0)") }
let terms = Vocabulary.keyterms(many)
check(terms.count < 500 && terms.first == "Term499", "36. keyterms stay within the token budget, newest first (\(terms.count))")

print("Scenario: a screenshot crops exactly the dragged area of the frozen screen")
// A 200x100-pixel "screen" at 2x scale (100x50 points): red top-left quadrant, blue elsewhere.
let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 50, width: 100, height: 50))
let screenImage = ctx.makeImage()!
// The top-left quadrant in view points (origin bottom-left): x 0-50, y 25-50.
let shotFile = Screenshot.save(screenImage, crop: NSRect(x: 0, y: 25, width: 50, height: 25),
  pointSize: NSSize(width: 100, height: 50), into: Store.root)
let shot = shotFile.flatMap { NSBitmapImageRep(data: try! Data(contentsOf: $0)) }
check(shot?.pixelsWide == 100 && shot?.pixelsHigh == 50, "37. the crop is the dragged size in pixels")
let corners = [(0, 0), (99, 0), (0, 49), (99, 49)].compactMap { shot?.colorAt(x: $0.0, y: $0.1) }
check(corners.count == 4 && corners.allSatisfy { $0.redComponent > 0.9 && $0.blueComponent < 0.1 },
  "38. every corner of the crop is inside the red quadrant")
check(shotFile?.lastPathComponent == "shot-1.png", "39. screenshots are numbered shot-N.png")
let flat = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
flat.setFillColor(CGColor(gray: 0.5, alpha: 1)); flat.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
check(Screenshot.looksBlank(flat.makeImage()!), "40. a flat gray snapshot is detected as blank (falls back to the crosshair)")
check(!Screenshot.looksBlank(screenImage), "41. a snapshot with real content is not blank")
let clipFile = Screenshot.nextFile(in: shotFile!.deletingLastPathComponent(), prefix: "clip", ext: "mov")
check(clipFile.lastPathComponent == "clip-1.mov" && Screenshot.isClip(clipFile) && !Screenshot.isClip(shotFile!),
  "42. screen recordings are clip-N.mov and told apart from screenshots")

print("Scenario: a screen recording is shrunk on stop and sent with still frames")
let movie = shotFile!.deletingLastPathComponent().appendingPathComponent("clip-2.mov")
_ = try run("/opt/homebrew/bin/ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc=size=3456x2234:rate=30:duration=12",
  "-c:v", "h264_videotoolbox", "-b:v", "11M", movie.path])
let bigBytes = (try fm.attributesOfItem(atPath: movie.path)[.size] as? Int) ?? 0
await Screenshot.shrink(movie)
let smallBytes = (try fm.attributesOfItem(atPath: movie.path)[.size] as? Int) ?? 0
let track = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video).first
let size = try await track?.load(.naturalSize) ?? .zero
// About clipBitrate x 12 s, give or take the encoder's rate control.
let budget = Double(Config.current.clipBitrate) * 12 / 8
check(size.width == 1280 && abs(size.height - 1280 * 2234 / 3456) < 2 && Double(smallBytes) < budget * 1.25,
  "43. a clip is re-encoded in place at 1280 wide, aspect kept, near clipBitrate (budget \(Int(budget) / 1000) KB) (\(Int(size.width))x\(Int(size.height)), \(bigBytes / 1000) KB -> \(smallBytes / 1000) KB)")
let frames = Screenshot.frames(of: movie)
check(frames.map(\.lastPathComponent) == ["clip-2-at-0m00s.jpg", "clip-2-at-0m05s.jpg", "clip-2-at-0m10s.jpg"],
  "44. a 12 s clip sends three frames, named by time (\(frames.map(\.lastPathComponent)))")
check(frames.allSatisfy { NSImage(contentsOf: $0) != nil }, "45. the frames are readable images")

print("Scenario: an audio clip is cut from the one voice recording")
let voiceFile = Store.root.appendingPathComponent("voice-cut.wav")
let voiceWriter = try WAVWriter(voiceFile)
func samples(_ value: Int16, _ count: Int) { [Int16](repeating: value, count: count).withUnsafeBufferPointer { voiceWriter.append($0) } }
samples(1, 16_000)                     // 1 s before the mic button
let soundFrom = voiceWriter.position
samples(7, 8_000)                      // 0.5 s marked as the audio clip
let soundTo = voiceWriter.position
samples(2, 16_000)                     // 1 s after
voiceWriter.close()
let soundFile = Store.root.appendingPathComponent("sound-1.wav")
try WAVWriter.cut(voiceFile, from: soundFrom, to: soundTo, into: soundFile)
let soundData = try Data(contentsOf: soundFile)
let soundSamples = soundData.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
check(soundFrom == 16_000 && soundTo == 24_000, "49. the mic button marks sample positions (\(soundFrom)..\(soundTo))")
check(soundSamples.count == 8_000 && soundSamples.allSatisfy { $0 == 7 },
  "50. the audio clip holds exactly the marked stretch, nothing before or after")
check(WAVWriter.repairHeader(soundFile).map { abs($0 - 0.5) < 0.001 } == true && Screenshot.isSound(soundFile),
  "51. the audio clip is a valid 0.5 s WAV, told apart as a sound")

print("Scenario: Send during a screen recording (it crashed the app once)")
// A real 2 s recording of the screen, into a temp folder. The completion closes the pill in the
// app, so it must run on the main thread: off it, AppKit killed the app mid-dictation.
let clipper = Screenshot()
let clipFolder = shotFile!.deletingLastPathComponent().appendingPathComponent("clip-run")
try fm.createDirectory(at: clipFolder, withIntermediateDirectories: true)
let (clipped2, onMain, recordingUntilDone, earlyClip): (URL?, Bool, Bool, LocalClip?) = await withCheckedContinuation { done in
  var stillRecording = true
  var readableBeforeCompression: LocalClip?
  clipper.startClip(into: clipFolder, onPreparing: {
    if let clip = clipper.preparingClip, Events.bytes(clipFolder.appendingPathComponent(clip.filename)) > 0 {
      readableBeforeCompression = clip
    }
  }) { file in
    done.resume(returning: (file, Thread.isMainThread, stillRecording, readableBeforeCompression))
  }
  DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
    clipper.stopClip()
    clipper.stopClip() // A duplicate stop must still produce a valid movie.
    // Between stop and the shrunk file, Send must still see a clip in progress.
    stillRecording = clipper.isRecordingClip
  }
}
check(onMain, "46. the clip's completion runs on the main thread")
check(recordingUntilDone, "47. a stopped clip counts as in progress until it is saved, so Send waits for it")
var clipWidth: CGFloat = 0
if let clipped2, let clipTrack = try await AVURLAsset(url: clipped2).loadTracks(withMediaType: .video).first {
  clipWidth = try await clipTrack.load(.naturalSize).width
}
check(clipped2 != nil && !clipper.isRecordingClip && clipWidth == 1280,
  "48. stopping saves the clip, shrunk to 1280 wide (\(Int(clipWidth)))")
check(earlyClip?.filename == clipped2?.lastPathComponent && earlyClip != nil
  && clipper.preparingClip == nil, "A readable original and the compressed clip share the advertised path")
var reference = LocalClip(filename: "clip-1.mov", bytes: 169_980_034)
check(reference.estimateSeconds == 25 && reference.note(in: clipFolder).contains("clip-1.mov"),
  "The observed game clip produces a rounded, conservative estimate and an exact path")
reference.compressionFinished = true
check(!reference.note(in: clipFolder).contains("roughly"),
  "A path shared after encoding finishes omits the preparation estimate")
try? fm.removeItem(at: clipFolder)

print("Scenario: Control+1 takes the whole screen without the mouse")
let keyShots = shotFile!.deletingLastPathComponent().appendingPathComponent("key-shots")
try fm.createDirectory(at: keyShots, withIntermediateDirectories: true)
let keyShot: URL? = await withCheckedContinuation { done in
  Screenshot().captureScreen(into: keyShots) { done.resume(returning: $0) }
}
let keyImage = keyShot.flatMap { NSImage(contentsOf: $0) }?.cgImage(forProposedRect: nil, context: nil, hints: nil)
check(keyShot?.lastPathComponent == "shot-1.png" && (keyImage?.width ?? 0) >= 1000 && !Screenshot.looksBlank(keyImage!),
  "52. a keyboard screenshot is the whole display, no selection needed (\(keyImage?.width ?? 0) px wide)")
try? fm.removeItem(at: keyShots)

print("Scenario: a screenshot over T3's 10 MiB image limit still sends")
let bigFolder = Store.root.appendingPathComponent("big-shot")
try fm.createDirectory(at: bigFolder, withIntermediateDirectories: true)
let noisy = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3456, pixelsHigh: 2234,
  bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
var rng = SystemRandomNumberGenerator()
for i in 0..<(noisy.bytesPerRow * 2234) { noisy.bitmapData![i] = UInt8.random(in: 0...255, using: &rng) }
let bigPNG = bigFolder.appendingPathComponent("shot-1.png")
try noisy.representation(using: .png, properties: [:])!.write(to: bigPNG)
let bigSize = (try fm.attributesOfItem(atPath: bigPNG.path)[.size] as! Int)
let fitted = Screenshot.fitForUpload(bigPNG)
let fittedSize = (try? fm.attributesOfItem(atPath: fitted.file.path)[.size] as? Int) ?? 0
check(bigSize > Screenshot.imageLimit && fitted.mimeType == "image/jpeg"
  && fitted.file.lastPathComponent == "shot-1.jpg" && fittedSize <= Screenshot.imageLimit
  && fm.fileExists(atPath: bigPNG.path),
  "53. a \(bigSize / 1_000_000) MB PNG goes as a \(fittedSize / 1_000_000) MB JPEG under the limit; the PNG stays")
let small = Screenshot.fitForUpload(keyShot ?? bigPNG, limit: Int.max)
check(small.mimeType == "image/png", "54. a screenshot under the limit goes as the PNG, untouched")
try? fm.removeItem(at: bigFolder)

print("Scenario: last viewed uses Desktop navigation, not activity")
let routing = Store.root.appendingPathComponent("routing")
try FileManager.default.createDirectory(at: routing, withIntermediateDirectories: true)
let first = "00000000-0000-4000-8000-000000000001"
let second = "00000000-0000-4000-8000-000000000002"
let codexDB = routing.appendingPathComponent("state_5.sqlite").path
let navigationDB = routing.appendingPathComponent(".codex-global-state.sqlite").path
try run("/usr/bin/sqlite3", [codexDB, """
  create table threads (id, title, archived, originator, source, attached_thread_parent_id);
  insert into threads values ('\(first)', 'Desktop', 0, 'Codex Desktop', 'vscode', null);
  insert into threads values ('\(second)', 'CLI', 0, 'Codex CLI', 'cli', null);
  """])
try run("/usr/bin/sqlite3", [navigationDB, """
  create table settings (key, value);
  insert into settings values ('desktop-last-route-v1', '{"route":"/local/\(first)"}');
  """])
check(try Desktop.resolve("codex:last-viewed", codexHome: routing) == "codex:" + first,
  "Codex selects the Desktop thread in the saved route")
try run("/usr/bin/sqlite3", [navigationDB, "update settings set value = '{\"route\":\"/c/\(first)\"}'"])
check((try? Desktop.resolve("codex:last-viewed", codexHome: routing)) == nil,
  "A saved regular chat route never resolves to a coding thread")
check((try? Desktop.resolve("codex:" + second, codexHome: routing)) == nil,
  "A fixed Codex ID must belong to a Desktop thread")

let claudeRoot = routing.appendingPathComponent("claude")
let claudeProfile = claudeRoot.appendingPathComponent(first).appendingPathComponent(second)
try FileManager.default.createDirectory(at: claudeProfile, withIntermediateDirectories: true)
try JSONSerialization.data(withJSONObject: [
  "lastKnownAccountUuid": first, "lastActiveOrgUuid": second,
]).write(to: routing.appendingPathComponent("config.json"))
for (id, focused, active) in [(first, 200, 200), (second, 100, 300)] {
  let localID = "local_" + id
  try JSONSerialization.data(withJSONObject: [
    "sessionId": localID, "cliSessionId": id, "title": "Fixture",
    "lastFocusedAt": focused, "lastActivityAt": active,
  ]).write(to: claudeProfile.appendingPathComponent(localID + ".json"))
}
check(try Desktop.resolve("claude:last-viewed", claudeHome: claudeRoot) == "claude:" + first,
  "Claude prefers the session focused most recently even when another is more active")
check(try Desktop.resolve("claude:local_" + second, claudeHome: claudeRoot) == "claude:" + second,
  "Fixed Claude Desktop IDs are translated to native CLI UUIDs for delivery")

let activity = """
  {"id":"first","from":"human:quick-send","target":"codex:test","result":"retry"}
  {"id":"second","from":"human:quick-send","target":"claude:test","result":"queued"}
  {"id":"first","from":"human:quick-send","target":"codex:test","result":"failed","error":"unreachable"}
  {"id":"third","from":"human:quick-send","target":"claude:test","result":"delivered"}
  {"id":"fourth","from":"human:quick-send","target":"codex:test","result":"queued","route":"cx session send"}
  """
try activity.write(to: routing.appendingPathComponent("activity.jsonl"), atomically: true, encoding: .utf8)
let receipts = Desktop.activity(for: ["first", "second", "third", "fourth"], inbox: routing)
check(receipts["first"]?.error == "unreachable" && receipts["second"] == nil
  && receipts["third"]?.outcome == "delivered" && receipts["fourth"]?.outcome == "tracker",
  "Desktop history distinguishes delivery, failure, tracker handoff, and initial queueing")

try? FileManager.default.removeItem(at: Store.root)
print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
