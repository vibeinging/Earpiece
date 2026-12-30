import { useEffect, useState } from "react";
import { convertFileSrc } from "@tauri-apps/api/core";
import { call, native } from "../lib/tauriClient";
import { Tool } from "./Icons";
export default function PlaybackCapsule({
  chunkId,
  close,
}: {
  chunkId: number;
  close: () => void;
}) {
  const [src, setSrc] = useState("");
  const [message, setMessage] = useState("读取录音…");
  useEffect(() => {
    let active = true;
    void call("get_chunk_audio_path", { chunkId })
      .then((path) => {
        if (!active) return;
        if (path) setSrc(convertFileSrc(path));
        else setMessage(native ? "这段录音已清理或未保存" : "演示记录未附原声");
      })
      .catch((e) => {
        if (active) setMessage(String(e));
      });
    return () => {
      active = false;
    };
  }, [chunkId]);
  return (
    <div className="glass row playback">
      {src ? (
        <>
          <small>整段录音</small>
          <audio
            autoPlay
            controls
            src={src}
            onError={() => {
              setSrc("");
              setMessage("无法播放本地录音");
            }}
          />
        </>
      ) : (
        message
      )}
      <Tool name="close" title="关闭回放" onClick={close} />
    </div>
  );
}
