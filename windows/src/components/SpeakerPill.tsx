import { useState } from "react";
import type { WindowProps } from "../App";
import { call } from "../lib/tauriClient";
import type { SegmentRecord } from "../types/ipc";
export default function SpeakerPill({
  segment,
  run,
}: {
  segment: SegmentRecord;
  run: WindowProps["run"];
}) {
  const [editing, edit] = useState(false);
  const name = segment.speakerLabel || "未知说话人";
  if (!editing)
    return (
      <button
        title="修改说话人"
        className={"tag " + (name === "我" ? "blue" : "")}
        onClick={() => edit(true)}
      >
        {name}
      </button>
    );
  return (
    <form
      className="row"
      onSubmit={(e) => {
        e.preventDefault();
        const speakerName = String(
          new FormData(e.currentTarget).get("name")
        ).trim();
        if (speakerName)
          void run(() =>
            call("assign_segment_speaker", {
              segmentId: segment.id,
              speakerName,
              isSelf: speakerName === "我",
            })
          ).then((ok) => {
            if (ok) edit(false);
          });
      }}
    >
      <input
        autoFocus
        aria-label="说话人"
        name="name"
        defaultValue={segment.speakerLabel ?? ""}
        required
      />
      <button>保存</button>
      <button type="button" onClick={() => edit(false)}>
        取消
      </button>
    </form>
  );
}
