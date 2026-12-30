import { useCallback, useEffect, useRef, useState } from "react";
import {
  call,
  currentLabel,
  native,
  subscribe,
  type Label,
} from "./lib/tauriClient";
import {
  IPC_EVENTS as E,
  type BootstrapPayload,
  type CopilotChatMessage,
  type CopilotTurn,
} from "./types/ipc";
import MainWindow from "./views/MainWindow";
import StealthHudWindow from "./views/StealthHudWindow";
import FloatingTodoWindow from "./views/FloatingTodoWindow";
import QuickNoteWindow from "./views/QuickNoteWindow";
import TrayPopoverWindow from "./views/TrayPopoverWindow";

export interface WindowProps {
  state: BootstrapPayload;
  run: (
    action: () => Promise<unknown>,
    success?: string,
    refresh?: boolean
  ) => Promise<boolean>;
  open: (label: Label) => void;
  revision: number;
  searchRequest: number;
}
const views = {
  main: MainWindow,
  hud: StealthHudWindow,
  "floating-todo": FloatingTodoWindow,
  "quick-note": QuickNoteWindow,
  tray: TrayPopoverWindow,
};
function upsert<T extends { id: string }>(items: T[], item: T) {
  return items.some((x) => x.id === item.id)
    ? items.map((x) => (x.id === item.id ? item : x))
    : [...items, item];
}
export default function App() {
  const [label, setLabel] = useState(currentLabel);
  const [state, setState] = useState<BootstrapPayload>();
  const [notice, setNotice] = useState("");
  const [revision, bump] = useState(0);
  const [searchRequest, search] = useState(0);
  const generation = useRef(0);
  const fail = useCallback(
    (err: unknown) =>
      setNotice(err instanceof Error ? err.message : String(err)),
    []
  );
  const reload = useCallback(async () => {
    const token = ++generation.current;
    const data = await call("bootstrap_state");
    if (token === generation.current) {
      setState(data);
      bump((n) => n + 1);
    }
  }, []);
  const run = useCallback(
    async (
      action: () => Promise<unknown>,
      success?: string,
      refresh = true
    ) => {
      try {
        await action();
        if (success) setNotice(success);
        if (refresh) await reload().catch(fail);
        return true;
      } catch (e) {
        fail(e);
        return false;
      }
    },
    [fail, reload]
  );
  const open = useCallback(
    (label: Label) => {
      void run(() => call("toggle_window", { label }), undefined, false);
    },
    [run]
  );
  useEffect(() => {
    if (!notice) return;
    const id = setTimeout(() => setNotice(""), 3500);
    return () => clearTimeout(id);
  }, [notice]);
  useEffect(() => {
    const refresh = () => void reload().catch(fail);
    let todoRequest = 0;
    const stop = subscribe((name, value) => {
      switch (name) {
        case E.OPEN_SEARCH:
          search((n) => n + 1);
          break;
        case E.AUDIO_LEVELS:
          setState(
            (s) => s && { ...s, audio: value as BootstrapPayload["audio"] }
          );
          break;
        case E.COPILOT_INSIGHT:
          setState(
            (s) => s && { ...s, insight: value as BootstrapPayload["insight"] }
          );
          break;
        case E.LIVE_TURN:
          setState(
            (s) =>
              s && {
                ...s,
                liveTurns: upsert(s.liveTurns, value as CopilotTurn).slice(
                  -100
                ),
              }
          );
          break;
        case E.COPILOT_CHAT:
          setState(
            (s) =>
              s && {
                ...s,
                chatMessages: Array.isArray(value)
                  ? value
                  : upsert(s.chatMessages, value as CopilotChatMessage),
              }
          );
          break;
        case E.TODOS_UPDATED: {
          const token = ++todoRequest;
          const bootstrap = generation.current;
          void call("list_todos", { includeDone: true })
            .then((todos) => {
              if (token === todoRequest && bootstrap === generation.current)
                setState((s) => s && { ...s, todos });
            })
            .catch(fail);
          break;
        }
        case E.TIMELINE_UPDATED:
        case E.MEETING_STATE:
        case E.MODEL_STATUS:
          refresh();
          break;
      }
    }, fail);
    function route(event: Event) {
      const target = (event as CustomEvent<Label>).detail;
      setLabel((l) => (l === target ? "main" : target));
    }
    if (!native) window.addEventListener("demo-window", route);
    window.addEventListener("focus", refresh);
    refresh();
    return () => {
      generation.current++;
      stop();
      window.removeEventListener("focus", refresh);
      window.removeEventListener("demo-window", route);
    };
  }, [reload, fail]);
  useEffect(() => {
    function keys(e: KeyboardEvent) {
      if (e.isComposing) return;
      if (e.key === "Escape" && label !== "main") {
        open(label);
        return;
      }
      if (e.ctrlKey && e.key.toLowerCase() === "k" && label === "main") {
        e.preventDefault();
        search((n) => n + 1);
      }
      if (!native && e.ctrlKey && e.altKey) {
        if (e.code === "KeyE") open("hud");
        if (e.code === "KeyN") open("quick-note");
        if (e.code === "KeyR") void run(() => call("toggle_recording"));
      }
    }
    window.addEventListener("keydown", keys);
    return () => window.removeEventListener("keydown", keys);
  }, [label, open, run]);
  const View = views[label];
  return (
    <div
      className={
        label === "main" ? "desktop" : native ? "overlay" : "overlay preview"
      }
    >
      {state ? (
        <View {...{ state, open, run, revision, searchRequest }} />
      ) : (
        <button onClick={() => void reload().catch(fail)}>重新加载耳返</button>
      )}
      {notice && (
        <button
          className="notice glass"
          role="status"
          onClick={() => setNotice("")}
        >
          {notice}
        </button>
      )}
    </div>
  );
}
