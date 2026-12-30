import { useState } from "react";
import type { WindowProps } from "../App";
import { call, localDay } from "../lib/tauriClient";
import { Icon, Tool } from "../components/Icons";
export default function QuickNoteWindow({ run, open }: WindowProps) {
  const [draft, setDraft] = useState("");
  const [busy, setBusy] = useState(false);
  async function save() {
    const text = draft.trim();
    if (!text || busy) return;
    setBusy(true);
    const ok = await run(() =>
      call("add_note", { day: localDay(), text, conversationStartMs: null })
    );
    setBusy(false);
    if (ok) {
      setDraft("");
      open("quick-note");
    }
  }
  return (
    <form
      className="glass quick"
      onSubmit={(e) => {
        e.preventDefault();
        void save();
      }}
    >
      <div className="row" data-tauri-drag-region>
        <Icon name="note" />
        <b data-tauri-drag-region className="grow">
          速记
        </b>
        <Tool
          name="close"
          title="关闭速记"
          onClick={() => open("quick-note")}
        />
      </div>
      <textarea
        autoFocus
        aria-label="速记内容"
        placeholder="记下刚才的想法…"
        value={draft}
        disabled={busy}
        onChange={(e) => setDraft(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) {
            e.preventDefault();
            void save();
          }
        }}
      />
      <div className="row">
        <small className="grow">Shift + Enter 换行</small>
        <button className="primary" disabled={!draft.trim() || busy}>
          保存速记
        </button>
      </div>
    </form>
  );
}
