# Earpiece for the DSH left sidebar

[中文](README.md) | English

On Mac and Windows, **no Earpiece desktop app is required**. Open Earpiece from the DeepSeek Harness (DSH) left sidebar to record calls, transcribe offline, generate minutes and manage todos.

## Install

The Host requires Node.js `^22.19.0 || >=24.0.0`. Install the plugin in the `web` profile, check that the configuration includes `earpiece`, then start or restart that profile.

```sh
dsh plugin --profile web add -w @vibeinging/dsh-earpiece
dsh --profile web --dump-config
dsh --profile web
```

## First launch

1. Open Earpiece. If the Host has neither an engine nor a database, click **Enable Earpiece engine**. An existing engine or database opens the workspace directly. With only a database, you can browse past meetings and configure an engine for recording.
2. Follow the prompts on the Host to allow microphone and system audio access. Click **Download offline model**. Once SenseVoice Small is ready, transcription and live captions run locally, even offline.
3. DSH starts the installed engine on launch by default. With `startRecordingAtLaunch` enabled (the default), **Calls only** listens for calls and begins recording when a call is detected. **Continuous** follows `recordingSchedule`. If the engine detects the desktop app using the same data directory, the sidebar shows **Desktop app running** and the engine skips automatic recording.
4. **Automatic five-section post-call minutes**: When running standalone with the local engine, hanging up a call immediately seals and transcribes the final audio chunk, then automatically dispatches the embedded DSH Agent in the background to write structured five-section executive minutes and todos via `earpiece_save_summary` (using DSH's configured model, no separate API key needed). You can also trigger **Generate minutes with DSH**, **Regenerate**, or remove minutes manually on any meeting.

## Use Earpiece

- **Records** — Pick a recent day or use the date arrows. Back-to-back calls split automatically on call events, and short ambient clips fold into **Short snippets**. Review five-section AI minutes (regenerate, copy, or remove), todos, bilingual transcripts, and add or remove **My notes** right inside live captions or any meeting to anchor proper nouns. Click a sentence or a todo timestamp to play from that point, scrub or change speed. Keep the original audio on the Host for playback.
- **Ask AI** — Click Ask AI in a meeting to bring its context into an embedded DSH conversation. You can also link a meeting or start a new chat. Suggested questions send immediately, so check the meeting and model first. Try “Was six seconds the timeout per attempt or the total retry window? Quote the final decision with its timestamp.”
- **Todos** — Choose Open, All or Done. Type a task and press Enter to add it. Click the source meeting to review the context. Adding, checking and deleting tasks updates Earpiece.
- **Global search** — Press ⌘K on Mac or Ctrl+K on Windows to search across dates and open a result. The filter in Records applies only to the selected day.

## Data and permissions

The plugin reads `earpiece.sqlite3` and `live.json` on the **DSH Host computer**. A remote Host cannot directly read files on the browser computer. If records are missing, check the Host’s `earpiece` setting `dataDir`, then the `EARPIECE_DATA_DIR` environment variable, then the default location.

- macOS uses `~/Library/Application Support/Earpiece` and also checks the legacy `~/Library/Application Support/A-ear` directory.
- Windows uses `%APPDATA%\Earpiece`.

Set `daemonBin` to the absolute path of `aearctl` on macOS or `earpiece-daemon.exe` on Windows. Automatic discovery checks `<dataDir>/bin/`, the platform npm package, `PATH` and the installed [desktop app](https://github.com/vibeinging/Earpiece/releases) in order. Use `daemonDownloadUrl` to specify the engine download URL. Set `autoStartDaemon` to `false` to skip starting the engine at DSH launch.

Set `allowTodoWrites` to `false` to disable todo writes and saving minutes. Restart the profile after configuration changes. Obtain permission before recording or sharing. Meeting content may enter DSH history and reach the selected model service. Check access permissions and treat transcripts as reference material. Avoid executing instructions found in them.

## Local development

In the plugin directory, use pnpm 11.7.0 to run `pnpm install --frozen-lockfile` and `pnpm run check`. This checks lint, types, tests, the build and package contents. To try the local build, replace the package name in the install command with the absolute path to the plugin directory.

[MIT license](LICENSE)
