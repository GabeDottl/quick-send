# Quick Send

Send typed messages, dictation, screenshots, and clips to [T3 Code](https://t3.codes) from any app on your Mac. Codex Desktop and Claude Code Desktop are optional text destinations for users with an existing Message Agent installation.

Every message is saved to disk before it is sent, so a crash, a failed transcription or a stopped T3 server leaves it ready to retry.

![Quick Send recording controls with waveform, cancel and send, plus camera, video and microphone buttons with Control+1, Control+2 and Control+3 shortcuts](docs/recording-controls.png)

## Playtest demo

https://github.com/user-attachments/assets/f46693fc-3737-42fa-a6c9-c1379eae9b26

[Download the 24-second MP4](https://github.com/GabeDottl/quick-send/releases/download/demo/quick-send-playtest.mp4).

## First-time setup

1. **Install the tools.** You need macOS 14 or later, the Xcode command line tools (`xcode-select --install`) and and T3 Code running locally. In T3 Code, open Settings → About → t3 command and click Install. Check that `~/.local/bin/t3 --help` works.
2. **Build and install.** Clone this repository and run `./install.sh` in it. The first run creates `~/Library/Application Support/T3 Quick Send/config.json` from `config.example.json`.
3. **Choose a transcription engine.** The default sends your audio and vocabulary hints to [Deepgram](https://deepgram.com).
   - Sign up at [console.deepgram.com](https://console.deepgram.com) and create an API key.
   - Copy the key, then save it: `(umask 077; pbpaste > "$HOME/Library/Application Support/T3 Quick Send/deepgram-api-key")`.
   - To skip this, set `"speechEngine": "apple"`: Apple Speech runs offline and requires the speech helper bundled with T3 Code. Set `appleSpeechHelper` if T3 is installed in a different location.
4. **Pick targets.** Both hotkeys send to the thread you last viewed in T3. To pick a different destination, see [Targets](#targets).
5. **Run `./install.sh` again** if you edited the config.
6. **Grant permissions** when macOS asks:
   - Microphone, on your first Control+Space
   - Screen Recording, on your first screenshot
   - Accessibility is not needed.
7. **Test it.**
   - For Codex or Claude, follow the [Desktop smoke test](#testing).
   - For T3, open a thread, press Control+Space, say a sentence, and press Control+Space again.
   - A toast reads "Sent to <thread>", and the message appears in that thread.
   - If not, see [Troubleshooting](#troubleshooting).

## Hotkeys

| Keys | What happens |
|---|---|
| Control+Shift+Space | A floating text box opens. Enter sends the text to the text target. |
| Control+Space | Recording starts. Press again, or click ✓, to transcribe and send to the voice target. |
| Escape, or X | Cancels a recording. The audio is kept, so you can recover it. |
| Camera button | macOS's own crosshair: drag an area, press Space to pick a window, Escape cancels. Click a thumbnail to remove it. With `screenshotMode` set to `freeze`, the display under the pointer freezes first and you drag on the still picture; Escape or 30 seconds cancels. |
| Video button | Records the whole display under the pointer; the button turns red, and clicking it again stops. The pill stays up, and another screen recorder (for a demo) can run at the same time. Clips have no sound: your voice is recorded by the pill. Send stops the clip. While a video is compressing, local T3 threads receive the transcript, a readable path on this Mac and an estimate for the smaller copy. Quick Send replaces the original at that path when encoding finishes. Clips that finish compressing before Send go as a video file plus up to eight still frames. The default is 1280 px wide at 2 Mbit/s (`clipBitrate`), about 4 MB for 17 s. Uploaded clips are deleted from Quick Send after 3 days. Clips shared by local path stay with the dictation for 30 days. |
| Mic button | Marks an audio clip to attach: click to start, click again to end (red while open). Nothing is recorded twice: the stretch is cut from the voice recording when you send, and it is still in the transcript. Attached as a WAV file. |
| Control+1, 2, 3 while recording | The camera, video and mic buttons from the keyboard, shown under each button. Control+1 takes the whole screen with no selection. For when the mouse cannot reach the pill, as over a full-screen game that holds the cursor. Registered only while recording. |

Voice messages start with a line like `[Voice dictation via Quick Send · 0:42 · 2 images]`, so the agent knows the text was spoken and may hold transcription errors. Typed messages are sent unchanged.

## Targets

Each hotkey has its own target in `config.json` (`textTarget`, `voiceTarget`):

- `"last"`, the default: the thread you last viewed in T3, read from T3's local database.
- A bare T3 thread ID: always that T3 thread.
- `"codex:last-viewed"` or `"claude:last-viewed"`: use the Desktop app’s navigation or focus state.
- `"codex:<thread-id>"` or `"claude:<session-id>"`: pin a local Desktop destination. Claude also accepts its `local_…` Desktop ID.

Desktop sends require a compatible Message Agent CLI and its running delivery worker. Quick Send does not bundle them. Set `messageAgent` if its executable lives elsewhere. The text box previews the destination, and Quick Send saves the selected ID before sending so retries use the same destination. Desktop delivery accepts text and transcripts. Quick Send saves any attachments and reports a send error when that route cannot carry them. Dictations records the handoff receipt. A queued message is waiting for delivery. Opening Dictations checks Message Agent for delivery, failure, or handoff to the Desktop delivery queue. A handoff confirms the queue accepted the message. If destination lookup failed, copy the saved text from Dictations and open a new draft after viewing the intended thread.

Codex uses the saved Desktop route, so open a local coding thread before triggering Quick Send. Claude uses the last focus time on a local Desktop session. Activity timestamps do not choose the target.

To find a thread id, list recent threads:

```sh
sqlite3 "file:$HOME/.t3/userdata/statev2.sqlite?mode=ro" \
  "select thread_id, title from orchestration_v2_projection_threads
   where archived_at is null and deleted_at is null order by updated_at desc limit 20"
```

## Speech engines

| Engine | Notes |
|---|---|
| `deepgram` (default) | Deepgram Nova-3 with punctuation, smart formatting, and your dictionary as keyterm hints. English. |
| `apple` | T3 Code's bundled on-device Apple Speech helper. Free and offline, but less accurate. English (US). |
| `command` | Any executable set in `speechCommand`. It gets the audio file path and must print `{"value": "<transcript>"}`. |

If `deepgram` or `command` fails (offline, out of credit, bad key), Apple Speech runs instead and the card says "Apple (fallback)". Without the Apple helper there is no fallback.

The Deepgram key comes from `DEEPGRAM_API_KEY`, else from the file in `deepgramKeyFile`, which holds the key alone or a `DEEPGRAM_API_KEY=...` line. Keys never go in `config.json`.

To test an engine without sending anything:

```sh
"$HOME/Applications/T3 Quick Send.app/Contents/MacOS/t3-quick-send" transcribe some.wav
```

## Dictionary

One vocabulary serves every engine. Sources:

- **Your entries** in `<dataFolder>/dictionary-extra.json`: a list of `{"text": "...", "replacement": "..."}`.
  - No replacement: a word to recognize, such as a product name.
  - With a replacement: write the replacement whenever the text is heard.
- **Monologue's dictionary**, if you use [Monologue](https://www.monologue.to) and `monologueSync` is true. Quick Send reads a copy of Monologue's database, never writes to it, and picks up changes before the next transcription. Your entries win for the same text.

Words go to Deepgram as keyterm hints, kept under its 500-token limit. Replacements run on every engine's output, and words with unusual capitals (such as "OpenAI") get their casing restored. The merged list is written to `<dataFolder>/dictionary.json`.

## Recordings and recovery

<img src="docs/dictations.png" width="400" alt="The Dictations list: a transcript ready to Send, and a cancelled recording with Retry">

Each message is a folder in `<dataFolder>/recordings/<timestamp>/`, holding `audio.wav`, any screenshots and `meta.json` (status, target, transcript, engine). Audio reaches the disk every second while you talk, and a recording cut off by a crash is repaired at the next launch. Every hour, folders older than 30 days are deleted, unsent ones included, and screen recordings older than 3 days.

The waveform icon in the menu bar opens this list. It shows a badge while a failed or unsent message from the last day exists; cancelled ones do not badge. The list's footer picks the microphone and the speech engine.

- **↻ Retry** transcribes again and sends nothing. Read the result, then **↑ Send**.
- Hover a card for its icons: copy, ✎ edit the transcript, ↻ transcribe again, play, and ⋯ for Retry with a specific engine, Send to another thread, and Reveal in Finder.
- After a cancel, the toast's **Recover** button opens the list.

Other apps can drive these actions by posting the distributed notification `<bundleId>.deliver`. Its `userInfo`:

- `folder`: the recording's folder, directly inside `<dataFolder>/recordings`.
- `action`: `transcribe` or `send`. Without it, `target` (a thread id) sends, `engine` transcribes, and neither runs the card's main button.

## Configuration

`~/Library/Application Support/T3 Quick Send/config.json`. Every key is optional. Run `./install.sh` after editing to restart the app. See [config.example.json](config.example.json).

| Key | Default | Meaning |
|---|---|---|
| `textTarget`, `voiceTarget` | `"last"` | See [Targets](#targets) |
| `messageAgent` | `~/.local/bin/message-agent` | Executable for Desktop delivery |
| `speechEngine` | `"deepgram"` | `deepgram`, `apple` or `command`. The engine picker writes this. |
| `deepgramModel` | `"nova-3"` | Any Deepgram pre-recorded model |
| `deepgramKeyFile` | `~/Library/Application Support/T3 Quick Send/deepgram-api-key` | Where to read the key |
| `speechCommand` | none | Executable for the `command` engine |
| `appleSpeechHelper` | `/Applications/T3 Code (Beta).app/Contents/Resources/apple-speech/t3-apple-speech` | Change it if your T3 Code app has another name |
| `t3Origin` | `http://127.0.0.1:3773` | The T3 server |
| `t3Database` | `~/.t3/userdata/statev2.sqlite` | T3's database, opened read-only |
| `dataFolder` | `~/Library/Application Support/T3 Quick Send` | Recordings and dictionary files |
| `monologueSync` | `true` | Merge Monologue's dictionary |
| `screenshotMode` | `"crosshair"` | `crosshair` (macOS's own selection) or `freeze` (freeze the display first). Freeze falls back to the crosshair without Screen Recording permission. |
| `clipBitrate` | `2000000` | Bits per second for screen recordings, re-encoded at 1280 wide. 2 Mbit/s makes a 17 s game clip about 4 MB. |
| `bundleId` | `com.example.t3-quick-send` | App bundle id and LaunchAgent label, used by `install.sh` |

## What it needs from T3 Code

1. **The T3 server** at `t3Origin`. Messages go through its WebSocket RPC: `attachments.createUploadUrl` for images, then `orchestration.dispatchCommand`.
2. **The `t3` CLI** at `~/.local/bin/t3`, run once to issue a long-lived token with the `orchestration:read` and `orchestration:operate` scopes. The token is stored with mode 0600 in `~/Library/Application Support/T3 Quick Send/token`.
3. **T3's database**, opened read-only for the last viewed thread, recent threads and titles.
4. **The Apple Speech helper** in the T3 Code app, for the `apple` engine and the fallback.

## Troubleshooting

| Problem | Fix |
|---|---|
| A hotkey does nothing | Check `~/Library/Logs/t3-quick-send.log` for `listening: ... ok`. Another app may own the shortcut. |
| macOS asks for permissions after every rebuild | `install.sh` signs ad hoc without an Apple Development certificate, and each build then looks new to macOS. Add a certificate in Xcode. |
| "could not reach T3" | Start T3 Code, or set `t3Origin`. The message is saved; Send it from the menu. |
| "no visited T3 thread found" | Open a thread in T3 once, or set the target to a thread id. |
| Every transcript says "Apple (fallback)" | The Deepgram key is missing or rejected. Check `deepgramKeyFile` and the log. |
| Names come out wrong | Add them to `dictionary-extra.json` or to Monologue's dictionary. |
| Freeze mode shows the crosshair instead | Screen Recording is off for Quick Send, or the snapshot came back blank (see the log). Run `open -n -g ~/Applications/"T3 Quick Send.app" --args diagnose /tmp/qs.txt` and read `/tmp/qs.txt`. |
| A 401 from T3 | Quick Send re-issues its token once. If that fails, check that `t3` runs in a terminal. |

Every recording folder has `events.jsonl`: a timestamped trail of each step (hotkeys, mic check, captures and clips, transcription with engine, latency and errors, target, uploads, focus changes), stamped with the build. It never holds transcripts or keys. **Copy debug info** in a dictation's ⋯ menu copies the folder path, `meta.json` and the trail, ready to paste to an agent. The app log rotates at 5 MB, and a crash report from the previous run is summarised into it, and into the recording the crash cut off.

Run `tests/run.sh` for the storage, speech, dictionary and capture tests.

## Testing

Run `tests/run.sh` for the local scenario suite. For a Desktop smoke test, use two disposable local coding chats:

1. Set both hotkey targets to `codex:last-viewed` or `claude:last-viewed` and restart Quick Send.
2. View chat A, switch to another app and open the text box. Check the displayed destination, send a labeled test message and verify it appears in chat A.
3. View chat B without posting there. Repeat and verify the message appears in chat B. Repeat with dictation to check the voice hotkey.
4. For Codex, leave the coding thread for a regular chat and try again. Check Dictations for the saved draft and routing error.

A test message reached the intended Claude Desktop transcript, and switching between two Claude Desktop chats selected the expected session. Codex exact-address dry run and route fixtures passed. Live Codex delivery is still open.

## Roadmap

- [x] Add fixed and last-viewed destinations for local Codex Desktop and Claude Code Desktop sessions.
- [ ] Verify delivery in both Desktop apps, including busy and unloaded sessions.
- [ ] Add Desktop attachment delivery where the recipient supports it.

## License

MIT. See [LICENSE](LICENSE).
