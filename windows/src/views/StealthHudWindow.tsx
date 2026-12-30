import { useState, useEffect, useLayoutEffect, useRef } from "react";
import type { WindowProps } from "../App";
import { call, resizeHud } from "../lib/tauriClient";
import { Icon, Tool } from "../components/Icons";
import MarkdownView from "../components/MarkdownView";
import type { CopilotTurn, PeerLanguageMode } from "../types/ipc";

const roleNames = { me: "我", peer: "对方", mixed: "现场" };

function AutomationSwitch({
  label,
  hint,
  checked,
  disabled,
  onChange,
}: {
  label: string;
  hint: string;
  checked: boolean;
  disabled: boolean;
  onChange: (enabled: boolean) => void;
}) {
  return (
    <label className="hud-switch" title={hint}>
      {label}
      <input
        type="checkbox"
        role="switch"
        checked={checked}
        disabled={disabled}
        onChange={(e) => onChange(e.target.checked)}
      />
    </label>
  );
}

function LiveCaptions({
  turns,
  expanded,
  onToggle,
}: {
  turns: CopilotTurn[];
  expanded: boolean;
  onToggle: () => void;
}) {
  const list = useRef<HTMLDivElement>(null);
  const follow = useRef(true);
  const toggle = expanded ? "收起字幕" : "展开字幕";

  // Follow live speech and late translations unless the user is reading back.
  useLayoutEffect(() => {
    const el = list.current;
    if (el && follow.current) el.scrollTop = el.scrollHeight;
  }, [turns, expanded]);

  return (
    <div className="hud-captions" data-expanded={expanded}>
      <div className="row">
        <Icon name="captions" />
        <b className="grow">实时字幕</b>
        <button
          type="button"
          title={toggle}
          aria-label={toggle}
          aria-expanded={expanded}
          aria-controls="live-captions"
          onClick={onToggle}
        >
          <Icon name={expanded ? "contract" : "expand"} />
        </button>
      </div>
      <div
        id="live-captions"
        ref={list}
        role="log"
        aria-label="实时字幕"
        tabIndex={0}
        onScroll={({ currentTarget: el }) => {
          follow.current = el.scrollHeight - el.clientHeight - el.scrollTop < 6;
        }}
      >
        {!turns.length && <span>等待发言…</span>}
        {turns.map((turn) => {
          const speaker = turn.speakerName?.trim() || roleNames[turn.role];
          return (
            <div className="hud-turn" data-role={turn.role} key={turn.id}>
              <b className="ellipsis" title={speaker}>
                {speaker}
              </b>
              <div>
                <span className={turn.isFinal ? undefined : "hud-draft"}>
                  {turn.text}
                </span>
                {turn.translatedText && (
                  <div className="hud-translation">{turn.translatedText}</div>
                )}
              </div>
            </div>
          );
        })}
      </div>
    </div>
  );
}

export default function StealthHudWindow({ state, run, open }: WindowProps) {
  const [mini, collapse] = useState(false);
  const [expanded, setExpanded] = useState(false);
  const [chat, setChat] = useState(false);
  const [draft, setDraft] = useState("");
  const [pending, setPending] = useState("");
  const [saving, setSaving] = useState(false);
  const { insight, stealthStatus, settings, chatMessages } = state;
  const unavailable = !settings.copilotEnabled
    ? "请先在「备战与设置」中启用副驾。"
    : !state.llmReady
    ? "请先在「备战与设置」中启用并配置 AI 模型。"
    : "";
  const autoPrompt = !unavailable && settings.autoPromptEnabled;
  const autoTranslate =
    !unavailable &&
    settings.peerLanguageMode !== "chinese" &&
    settings.autoTranslateEnabled;
  const last = state.liveTurns.at(-1);
  const log = useRef<HTMLDivElement>(null);
  const busy = !!pending || chatMessages.some((m) => m.isStreaming);
  useEffect(() => {
    if (chat && log.current) log.current.scrollTop = log.current.scrollHeight;
  }, [chat, chatMessages, pending, mini]);
  function resize(next: boolean) {
    void run(
      async () => {
        await resizeHud(next);
        collapse(next);
      },
      undefined,
      false
    );
  }
  async function configure(action: () => Promise<unknown>) {
    setSaving(true);
    try {
      await run(action);
    } finally {
      setSaving(false);
    }
  }
  async function ask(message: string) {
    if (!message || busy) return;
    setPending(message);
    setDraft("");
    const ok = await run(() =>
      chat
        ? call("send_agent_chat", { message })
        : call("trigger_copilot_query", { query: message })
    );
    if (!ok) setDraft(message);
    setPending("");
  }
  if (mini)
    return (
      <div className="glass row pill mini" data-tauri-drag-region>
        <Icon name="wave" />
        <button
          className="ellipsis"
          aria-label="展开提词"
          onClick={() => resize(false)}
        >
          {last?.mentionsMe ? "点到你了" : insight.focus || "耳返"}
        </button>
        <Tool name="close" title="关闭提词" onClick={() => open("hud")} />
      </div>
    );
  return (
    <div className="glass hud">
      <header className="row hud-header" data-tauri-drag-region>
        <img src="/app-icon.png" alt="耳返" data-tauri-drag-region />
        <b aria-hidden="true" data-tauri-drag-region>
          耳返
        </b>
        <AutomationSwitch
          label="自动提词"
          hint={unavailable || "听到问题时，自动查资料并给出回复建议"}
          checked={autoPrompt}
          disabled={!!unavailable || saving}
          onChange={(autoPromptEnabled) =>
            void configure(() =>
              call("set_copilot_automation", { autoPromptEnabled })
            )
          }
        />
        <AutomationSwitch
          label="自动翻译"
          hint={
            unavailable ||
            "将对方的英语发言翻译成中文，暂停时保留原话和已有译文"
          }
          checked={autoTranslate}
          disabled={!!unavailable || saving}
          onChange={(autoTranslateEnabled) =>
            void configure(() =>
              call("set_copilot_automation", { autoTranslateEnabled })
            )
          }
        />
        <Tool name="minus" title="收起提词" onClick={() => resize(true)} />
        <Tool name="close" title="关闭提词" onClick={() => open("hud")} />
      </header>
      <div className="row hud-tools">
        <div className="tabs">
          <button aria-pressed={!chat} onClick={() => setChat(false)}>
            会中
          </button>
          <button aria-pressed={chat} onClick={() => setChat(true)}>
            问 AI
          </button>
        </div>
        <button
          className={"tag " + (stealthStatus.active ? "green" : "orange")}
          title={stealthStatus.platformNote}
          aria-label={stealthStatus.active ? "防投屏已开启" : "未防投屏"}
          disabled={!stealthStatus.supported}
          onClick={() =>
            void run(() =>
              call("set_stealth_protection", { enabled: !stealthStatus.active })
            )
          }
        >
          <Icon name="shield" />
          {stealthStatus.active ? "防投屏" : "未防投屏"}
        </button>
        {chat ? (
          <button
            disabled={busy}
            onClick={() => void run(() => call("clear_agent_chat"))}
          >
            清空对话
          </button>
        ) : (
          <select
            aria-label="对方语言"
            title="对方语言。选择中文会关闭自动翻译，选择英语或双语会开启自动翻译。"
            value={settings.peerLanguageMode}
            disabled={saving}
            onChange={(e) => {
              const mode = e.target.value as PeerLanguageMode;
              void configure(() => call("set_peer_language_mode", { mode }));
            }}
          >
            <option value="bilingualAuto">双语</option>
            <option value="english">英语</option>
            <option value="chinese">中文</option>
          </select>
        )}
      </div>
      {chat ? (
        <div className="scroll" ref={log}>
          {chatMessages.map((m) => (
            <section className={"message " + m.role} key={m.id}>
              <b>{m.role === "user" ? "我" : "耳返"}</b>
              {m.toolSteps.map((step) => (
                <details key={step.id}>
                  <summary>
                    {step.toolName} ·{" "}
                    {
                      {
                        running: "执行中",
                        succeeded: "已完成",
                        error: "失败",
                      }[step.status]
                    }{" "}
                    {step.durationMs != null && step.durationMs + " ms"}
                  </summary>
                  {step.argumentSummary}
                  <br />
                  {step.resultSummary}
                </details>
              ))}
              <MarkdownView text={m.text} />
              <small>{m.citations.join(" · ")}</small>
              {m.isStreaming && "生成中…"}
            </section>
          ))}
          {pending && <p>正在核实…</p>}
          {!busy &&
            [
              "刚才那个人说的啥意思？",
              "上次会议定的交付时间是什么时候？",
              "总结本场待办",
            ].map((q) => (
              <button key={q} className="link" onClick={() => void ask(q)}>
                {q}
              </button>
            ))}
        </div>
      ) : (
        <>
          <div className="row hud-meeting">
            <Icon name="wave" />
            <small className="ellipsis">
              {state.audio.activeMeeting?.displayName || "等待会议"}
            </small>
            {last?.mentionsMe && <span className="tag orange">点到你了</span>}
          </div>
          <div className="hud-live">
            <LiveCaptions
              turns={state.liveTurns}
              expanded={expanded}
              onToggle={() => setExpanded(!expanded)}
            />
            <LiveInsights
              insight={insight}
              run={run}
              pauseHint={
                unavailable ||
                (!autoPrompt ? "自动提词已暂停，字幕继续更新。" : "")
              }
            />
          </div>
        </>
      )}
      <form
        className="row"
        onSubmit={(e) => {
          e.preventDefault();
          void ask(draft.trim());
        }}
      >
        <input
          aria-label={chat ? "问 AI" : "手动提词"}
          value={draft}
          maxLength={2000}
          onChange={(e) => setDraft(e.target.value)}
          placeholder={chat ? "问 AI，关于这场会议…" : "输入问题，获取提词…"}
        />
        {chat && busy ? (
          <button
            type="button"
            onClick={() => void run(() => call("cancel_agent_chat"))}
          >
            停止
          </button>
        ) : (
          <button
            className="primary"
            aria-label="发送"
            disabled={busy || !draft.trim()}
          >
            <Icon name="send" />
          </button>
        )}
      </form>
    </div>
  );
}

function LiveInsights({
  insight,
  run,
  pauseHint,
}: Pick<WindowProps, "run"> & {
  insight: WindowProps["state"]["insight"];
  pauseHint: string;
}) {
  const { evidence, focus, subtext, replies, interjectionCue, isStreaming } =
    insight;
  const searching = !!insight.activeSearchStatus?.trim();
  const pane = useRef<HTMLDivElement>(null);

  useLayoutEffect(() => {
    // A new lookup should be visible even after scrolling through a long reply.
    if (pane.current && (searching || isStreaming)) pane.current.scrollTop = 0;
  }, [searching, isStreaming]);

  if (pauseHint && insight.lastTriggerReason !== "manualQuery")
    return (
      <div className="hud-insights scroll" role="region" aria-label="提词建议">
        <div className="row hud-cue" role="status">
          <Icon name="pause" />
          {pauseHint}
        </div>
      </div>
    );

  return (
    <div
      className="hud-insights scroll"
      ref={pane}
      tabIndex={0}
      role="region"
      aria-label="提词建议"
    >
      {focus && (
        <div className="hud-focus">
          <b>对话焦点</b>
          <span className={searching ? "ellipsis" : undefined} title={focus}>
            {focus}
          </span>
        </div>
      )}
      {searching && (
        <div className="hud-search" role="status">
          正在查询本地资料…
        </div>
      )}
      {subtext && <MarkdownView text={subtext} />}
      {evidence && (
        <div className="hud-evidence">
          <span
            className={
              "tag " + (evidence.isFactMismatchWarning ? "orange" : "green")
            }
          >
            <Icon name={evidence.isFactMismatchWarning ? "warning" : "doc"} />
            {evidence.isFactMismatchWarning ? "事实出入" : "本地查证"}
          </span>
          <MarkdownView text={evidence.conclusion.replace(/^⚠️?\s*/, "")} />
          {!!evidence.citations.length && (
            <div className="row wrap">
              {evidence.citations.map((citation, i) => (
                <span className="tag" key={i}>
                  <Icon name="doc" />
                  {citation}
                </span>
              ))}
            </div>
          )}
        </div>
      )}
      {replies.map((reply, i) => (
        <button
          className="reply"
          key={i}
          onClick={() =>
            void run(
              () => navigator.clipboard.writeText(reply.primaryText),
              "已复制台词",
              false
            )
          }
        >
          <b className="row between">
            {reply.stance}
            <Icon name="copy" />
          </b>
          {reply.primaryText}
          {reply.chineseHint && <small>{reply.chineseHint}</small>}
        </button>
      ))}
      {interjectionCue && (
        <div className="row hud-cue" title="插话时机">
          <Icon name="clock" />
          {interjectionCue}
        </div>
      )}
      {isStreaming && !searching && (
        <small role="status">正在整理接话建议…</small>
      )}
      {!focus &&
        !subtext &&
        !evidence &&
        !replies.length &&
        !interjectionCue &&
        !isStreaming &&
        !searching && (
          <div className="row hud-cue">
            <Icon name="wave" />
            听到问题时，耳返会自动查资料，给你回复建议。
          </div>
        )}
    </div>
  );
}
