import type { WindowProps } from "../App";
import { call, native } from "../lib/tauriClient";
import { Icon, Tool } from "../components/Icons";
export function Recording({
  state: { audio },
  run,
}: Pick<WindowProps, "state" | "run">) {
  const recording = audio.state.startsWith("recording");
  const status = {
    stopped: "已暂停",
    armedForMeetings: "等待会议",
    pausedByRule: "定时或锁屏暂停中",
    recordingDualTrack: "双轨分声道录制中",
    recordingMicOnly: "麦克风录制中",
    recordingSystemOnly: "闭麦听会",
  }[audio.state];
  return (
    <div className="row recording">
      <i className={recording ? "dot rec" : "dot"} />
      {audio.activeMeeting?.displayName} {status}
      <Tool
        name={audio.state === "stopped" ? "play" : "pause"}
        title={audio.state === "stopped" ? "开始录音" : "暂停录音"}
        onClick={() => void run(() => call("toggle_recording"))}
      />
    </div>
  );
}
export default function TrayPopoverWindow({ state, run, open }: WindowProps) {
  const muted = state.audio.isMutedListenOnly;
  return (
    <div className="glass tray">
      <div className="row" data-tauri-drag-region>
        <img src="/app-icon.png" alt="" />
        <b className="grow" data-tauri-drag-region>
          耳返 Earpiece
        </b>
        <Tool name="close" title="关闭托盘" onClick={() => open("tray")} />
      </div>
      <Recording {...{ state, run }} />
      <div className="row between">
        <select
          aria-label="录音模式"
          value={state.settings.recordingMode}
          onChange={(e) => {
            const mode =
              e.target.value === "continuous" ? "continuous" : "meetingsOnly";
            void run(() => call("set_recording_mode", { mode }));
          }}
        >
          <option value="meetingsOnly">仅会议</option>
          <option value="continuous">全天录制</option>
        </select>
        <label>
          <input
            type="checkbox"
            checked={muted}
            onChange={() =>
              void run(() =>
                call("set_mute_mic_listen_only", { muted: !muted })
              )
            }
          />
          闭麦听会
        </label>
      </div>
      <button onClick={() => open("hud")}>
        <Icon name="wave" />
        隐身提词<small>Ctrl + Alt + E</small>
      </button>
      <button onClick={() => open("quick-note")}>
        <Icon name="note" />
        速记<small>Ctrl + Alt + N</small>
      </button>
      <button onClick={() => open("floating-todo")}>
        <Icon name="todo" />
        悬浮待办
      </button>
      <button onClick={() => open("main")}>
        <Icon name="doc" />
        主窗口
      </button>
      <button
        onClick={() =>
          void run(
            () => call("quit_app"),
            native ? undefined : "演示录音已停止"
          )
        }
      >
        退出耳返
      </button>
    </div>
  );
}
