# AGENTS.md

T3 Quick Send is a small macOS app in Swift: hotkeys that send typed or dictated messages to T3 Code threads. See README.md for what it does and how it is configured. Setup for a new user is README's "First-time setup"; Deepgram is the default and recommended engine, Apple Speech the offline fallback.

## Build and test
- `./install.sh` builds, signs, installs and restarts the app. Check that nothing is recording first: a reinstall stops a recording in progress (`grep -l '"recording"' <dataFolder>/recordings/*/meta.json`).
- `tests/run.sh` runs the scenario tests. They use temp folders and a temp config, never the real ones.
- Test speech engines with `t3-quick-send transcribe <wav>`, which prints and exits. Do not test failures through the installed app: it sends messages and shows toasts on the user's screen.

## Rules
- Never write to T3's database or Monologue's files. Read T3 with `mode=ro`; read Monologue only through a copy.
- Keep personal values (thread ids, paths, keys, bundle ids) out of the code. They belong in config.json, which is not in git.
- Keys never go in config, logs or command arguments.
