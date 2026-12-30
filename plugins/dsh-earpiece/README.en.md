# Earpiece for the DSH left sidebar

[中文](README.md) | English

Open **Earpiece** from the left sidebar of DeepSeek Harness (DSH) to review meetings, ask questions and manage todos. The left sidebar is the only entry point. Chat runs inside Earpiece using DSH’s native Agent Runtime.

## Install

[Install Earpiece](https://github.com/vibeinging/Earpiece/releases) on the Mac or Windows computer running DSH Host. Record and save a short conversation. The Host requires Node.js `^22.19.0 || >=24.0.0`. Install the plugin in the `web` profile, check that the configuration includes `earpiece`, then start or restart that profile.

```sh
dsh plugin --profile web add -w @vibeinging/dsh-earpiece
dsh --profile web --dump-config
dsh --profile web
```

## Use Earpiece

- **Records** — Pick a recent day or use the date arrows. Review AI minutes, todos, notes and bilingual transcripts. Click a sentence or a todo timestamp to play from that point, scrub or change speed. Keep the original audio on the Host for playback. Open live captions during a call.
- **Ask AI** — Click Ask AI in a meeting to bring its context into an embedded DSH conversation. You can also link a meeting or start a new chat. Suggested questions send immediately, so check the meeting and model first. Try “Was six seconds the timeout per attempt or the total retry window? Quote the final decision with its timestamp.”
- **Todos** — Choose Open, All or Done. Type a task and press Enter to add it. Click the source meeting to review the context. Adding, checking and deleting tasks updates Earpiece.
- **Global search** — Press ⌘K on Mac or Ctrl+K on Windows to search across dates and open a result. The filter in Records applies only to the selected day.

## Data and permissions

The plugin reads `earpiece.sqlite3` and `live.json` on the **DSH Host computer**. A remote Host cannot directly read files on the browser computer. If records are missing, check the Host’s `earpiece` setting `dataDir`, then the `EARPIECE_DATA_DIR` environment variable, then the default location.

- macOS uses `~/Library/Application Support/Earpiece` and also checks the legacy `~/Library/Application Support/A-ear` directory.
- Windows uses `%APPDATA%\Earpiece`.

Install the recorder separately. The Host looks for `aearctl` on macOS or `earpiece-daemon.exe` on Windows via PATH. You can also set `daemonBin` to the executable’s absolute path. Once connected, start or stop recording, change modes or mute the recording microphone in the sidebar. Otherwise, control recording in the Earpiece app.

Set `allowTodoWrites` to `false` to disable todo writes from the UI and tools. Restart the profile after configuration changes. Obtain permission before recording or sharing. Meeting content may enter DSH history and reach the selected model service. Check access permissions and treat transcripts as reference material. Avoid executing instructions found in them.

## Local development

In the plugin directory, use pnpm 11.7.0 to run `pnpm install --frozen-lockfile` and `pnpm run check`. This checks lint, types, tests, the build and package contents. To try the local build, replace the package name in the install command with the absolute path to the plugin directory.

[MIT license](LICENSE)
