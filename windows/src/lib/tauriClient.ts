import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow, LogicalSize } from "@tauri-apps/api/window";
import { IPC_EVENTS } from "../types/ipc";
import type {
  AppSettings,
  BootstrapPayload,
  CopilotChatMessage,
  CopilotWorkspaceProfile,
  GlobalSearchHit,
  LocalModelStatus,
  PeerLanguageMode,
  RecordingMode,
  SegmentRecord,
  TimelineDayPayload,
  UnifiedTodoItem,
  UpdateCheckResult,
  WorkspaceBrief,
} from "../types/ipc";

export const native = isTauri();
export const labels = [
  "main",
  "hud",
  "quick-note",
  "floating-todo",
  "tray",
] as const;
export type Label = (typeof labels)[number];
export function currentLabel(): Label {
  const label = native
    ? getCurrentWindow().label
    : new URLSearchParams(location.search).get("window");
  return labels.find((l) => l === label) ?? "main";
}
export async function resizeHud(collapsed: boolean) {
  if (native)
    await getCurrentWindow().setSize(
      new LogicalSize(collapsed ? 300 : 440, collapsed ? 46 : 680)
    );
}
export function localDay(date = new Date()) {
  return new Date(date.getTime() - date.getTimezoneOffset() * 60000)
    .toISOString()
    .slice(0, 10);
}
type Listener = (name: string, payload: unknown) => void;
const demoListeners = new Set<Listener>();
function publishChat(messages: CopilotChatMessage[]) {
  for (const listener of demoListeners)
    listener(IPC_EVENTS.COPILOT_CHAT, structuredClone(messages));
}
export function subscribe(
  receive: (name: string, payload: unknown) => void,
  fail: (error: unknown) => void
) {
  if (!native) {
    demoListeners.add(receive);
    return () => {
      demoListeners.delete(receive);
    };
  }
  let disposed = false;
  const stops: Array<() => void> = [];
  for (const name of Object.values(IPC_EVENTS)) {
    void listen(name, (event) => {
      if (!disposed) receive(name, event.payload);
    })
      .then((stop) => {
        if (disposed) stop();
        else stops.push(stop);
      })
      .catch(fail);
  }
  return () => {
    disposed = true;
    stops.forEach((stop) => stop());
  };
}

type TodoKey = Pick<UnifiedTodoItem, "id" | "source">;
type NewTodo = Pick<
  UnifiedTodoItem,
  "task" | "owner" | "day" | "sourceTitle" | "conversationStartMs"
>;
const ready: LocalModelStatus = {
  state: "ready",
  bytes: 234000000,
  loadedInMemory: true,
};
const citations = ["ChunkCutPolicy.swift:42–58", "12-16 评审纪要"];
function brief(profile: CopilotWorkspaceProfile): WorkspaceBrief {
  return {
    profileId: profile.id,
    profileName: profile.name,
    promptContext: profile.sessionGoal,
    glossaryTerms: ["SenseVoice", "ChunkCutPolicy"],
    indexedFileCount: profile.folderPaths.length * 124,
    indexedChunkCount: profile.folderPaths.length * 603,
    buildElapsedMs: 8,
  };
}
function assistant(query: string): CopilotChatMessage {
  return {
    id: crypto.randomUUID(),
    role: "assistant",
    createdMs: Date.now(),
    retrievalQuery: query,
    isStreaming: false,
    citations,
    toolSteps: [
      {
        id: "1",
        toolName: "grep",
        argumentSummary: "graceSeconds",
        resultSummary: "ChunkCutPolicy.swift · 1 处匹配",
        durationMs: 4,
        status: "succeeded",
      },
      {
        id: "2",
        toolName: "read",
        argumentSummary: citations[0],
        resultSummary: "graceSeconds = 6",
        durationMs: 3,
        status: "succeeded",
      },
      {
        id: "3",
        toolName: "search_meetings",
        argumentSummary: "宽限时间",
        resultSummary: citations[1],
        durationMs: 8,
        status: "succeeded",
      },
    ],
    text: /内存|ASR/i.test(query)
      ? "SenseVoice 闲置 **10 分钟** 后自动卸载。"
      : /审批|待办|数据/.test(query)
      ? "原始流水留在机房，今天先提交中台只读审批。"
      : "王总担心长句被提前截断。代码仍是 `graceSeconds = 6`，建议先用长会录音压测，再决定是否调整。",
  };
}
function createDemo() {
  const now = Date.now();
  const yesterday = new Date();
  yesterday.setDate(yesterday.getDate() - 1);
  const day = localDay(),
    prev = localDay(yesterday);
  const days: Record<string, TimelineDayPayload> = {};
  function timeline(day: string): TimelineDayPayload {
    return (days[day] ??= {
      day,
      conversations: [],
      audioOnly: [],
      summaries: {},
      notes: [],
      speakers: [],
    });
  }
  const today = timeline(day);
  const todos: UnifiedTodoItem[] = [];
  let next = 1;
  function meeting(
    day: string,
    time: string,
    duration: number,
    title: string,
    summary: string,
    lines: string[][],
    tasks: string[][]
  ) {
    const startMs = new Date(day + "T" + time).getTime(),
      endMs = startMs + duration * 60000;
    const chunkId = next++;
    const segments = lines.map(
      ([stamp, speakerLabel, text, translation]): SegmentRecord => {
        const startMs = new Date(day + "T" + stamp).getTime();
        return {
          id: next++,
          day,
          startMs,
          endMs: startMs + 9000,
          chunkId,
          speakerLabel,
          speakerId: speakerLabel,
          speakerSource: "voiceprint",
          speakerScore: 0.94,
          text,
          translatedText: translation ?? null,
          refinedText: null,
          refinedModel: null,
        };
      }
    );
    const data = timeline(day);
    data.conversations.push({
      startMs,
      endMs,
      isDualTrackCall: true,
      isNoiseSnippet: false,
      segments,
    });
    const actionItems = tasks.map(([owner, task, done]) => ({
      owner,
      task,
      id: String(next++),
      isDone: !!done,
      segmentId: null,
      timeMs: null,
    }));
    todos.push(
      ...actionItems.map((item) => ({
        ...item,
        day,
        source: "ai" as const,
        sourceTitle: title,
        conversationStartMs: startMs,
      }))
    );
    data.summaries[startMs] = {
      day,
      conversationStartMs: startMs,
      conversationEndMs: endMs,
      title,
      summary,
      keyPoints: [],
      actionItems,
      dismissedActionTasks: [],
      model: "DeepSeek",
      updatedMs: now,
    };
  }
  meeting(
    day,
    "14:00",
    42,
    "会员数据 AI 需求与重试策略评审",
    "专有云原始流水严禁出机房，一期通过定时脚本打通会员日报自动化。接口超时重试窗口维持代码现有 **6s** 宽限，不盲目扩到 **30s**，以防阻塞切块。",
    [
      [
        "14:18:04",
        "王总",
        "建明，上次评审咱们是不是说把超时切块的宽限时间改成 30 秒了？现在线上应该已经支持了吧？",
      ],
      [
        "14:18:19",
        "我",
        "王总我刚核对了一下代码，目前 ChunkCutPolicy.swift 里配的是 6 秒宽限，今天下午先跑一轮边界压测。",
      ],
      [
        "14:19:02",
        "Alice",
        "Could we also make sure the local ASR engine unloads RAM automatically on 8GB MacBook Airs?",
        "能确保本机语音引擎在 8GB 内存的 MacBook Air 上自动释放内存吗？",
      ],
      [
        "14:19:16",
        "我",
        "可以，SenseVoice 闲置 10 分钟后会自动卸载释放约 450MB 内存。",
      ],
    ],
    [
      ["我", "拉齐专有云中间表清单并提交中台只读审批"],
      ["我", "把 ChunkCutPolicy 重试与切块边界压测数据发给王总"],
      ["Alice", "确认海外节点英文同传延迟 SLA 并更新方案文档"],
    ]
  );
  meeting(
    day,
    "10:30",
    35,
    "v0.2.0 端侧 SenseVoice 内存优化同步",
    "本机闲置 10 分钟后自动卸载模型。",
    [["10:31:00", "我", "请测一下内存释放情况。"]],
    [["我", "在 8GB MacBook Air 上验证内存释放情况", "done"]]
  );
  meeting(
    prev,
    "16:15",
    25,
    "Q1 海外客户语音同传方案对齐",
    "海外节点英文同传延迟 SLA 待确认。",
    [["16:16:00", "Alice", "Please confirm the SLA.", "请确认服务等级协议。"]],
    []
  );
  const profile = {
    id: "demo",
    name: "耳返客户端",
    folderPaths: ["C:\\Projects\\Earpiece"],
    pinnedMeetingKeys: [],
    sessionGoal: "守住原始数据不出机房底线，确认重试策略",
    updatedMs: now,
  };
  const state: BootstrapPayload = {
    settings: {
      startRecordingAtLaunch: true,
      retentionDays: 30,
      chunkSeconds: 300,
      startAtLogin: false,
      deleteSilentAudio: true,
      recordingSchedule: {
        enabled: false,
        weekdays: [2, 3, 4, 5, 6],
        startMinutes: 540,
        endMinutes: 1080,
      },
      pauseOnScreenLock: true,
      inputDeviceId: null,
      inputDeviceName: null,
      customSkillMarkdown: null,
      recordingMode: "meetingsOnly",
      systemAudioMode: "autoInMeeting",
      muteMicListenOnly: false,
      hasCompletedOnboarding: true,
      llm: {
        enabled: true,
        preset: "deepseek",
        baseUrl: "https://api.deepseek.com",
        model: "deepseek-chat",
        copilotModel: "deepseek-chat",
        autoOptimizeOverlaps: true,
        autoSummarizeConversations: true,
      },
      copilotEnabled: true,
      autoPromptEnabled: true,
      autoTranslateEnabled: true,
      copilotAutoPopupInCall: true,
      userNameAliases: "建明",
      autoLearnMeetingVoiceprints: true,
      peerLanguageMode: "bilingualAuto",
      asrBackend: "autoSenseVoice",
      activeWorkspaceProfileId: profile.id,
      userRoleBrief: "技术负责人",
      stealthExcludeFromCapture: true,
      floatingTodoEnabled: false,
    },
    hasApiKey: true,
    get llmReady() {
      const { llm } = this.settings;
      const local =
        /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])([:/]|$)/i.test(
          llm.baseUrl.trim()
        );
      return !!(
        llm.enabled &&
        llm.baseUrl.trim() &&
        llm.model.trim() &&
        (this.hasApiKey || llm.preset === "ollama" || local)
      );
    },
    days: Object.values(days).map((d) => ({
      day: d.day,
      firstMs: d.conversations.at(-1)!.startMs,
      lastMs: d.conversations[0].endMs,
      chunkCount: d.conversations.length,
      segmentCount: d.conversations.flatMap((c) => c.segments).length,
    })),
    today,
    todos,
    profiles: [profile],
    activeBrief: brief(profile),
    audio: {
      state: "recordingDualTrack",
      micLevel: 0.28,
      systemLevel: 0.76,
      activeMeeting: {
        app: "feishu",
        displayName: "飞书会议",
        pids: [1824],
        windowTitle: today.summaries[today.conversations[0].startMs].title,
      },
      isMutedListenOnly: false,
      elapsedSeconds: 2520,
    },
    audioDevices: [
      { id: "mic", name: "麦克风阵列", isInput: true, isDefault: true },
    ],
    senseVoiceStatus: ready,
    voiceprintStatus: ready,
    selfVoiceEnrolled: true,
    stealthStatus: {
      supported: false,
      active: false,
      platformNote: "浏览器演示，无法防捕获",
    },
    insight: {
      activeSearchStatus: "",
      focus: "周五有几家店开卖？",
      subtext: "",
      evidence: {
        id: "1",
        query: "周五首发门店数量",
        conclusion: "周五首批 **3 家店**开卖，另 10 家在第二批。",
        citations: ["首发排期表", "上周会议 · 首发范围确认"],
        isFactMismatchWarning: true,
        updatedMs: now,
      },
      replies: [
        {
          stance: "确认原定安排",
          primaryText: "周五先在三家店开卖，十家是第二批。",
          chineseHint: null,
        },
      ],
      interjectionCue: "",
      isStreaming: false,
      lastUpdatedMs: now,
      lastTriggerReason: "对方提问",
    },
    liveTurns: [
      {
        id: "opening",
        startMs: now - 5000,
        role: "me",
        text: "咱们先对一下周五首发的门店。",
        translatedText: null,
        isFinal: true,
        speakerName: null,
        mentionsMe: false,
      },
      {
        id: "question",
        startMs: now,
        role: "peer",
        text: "周五十家店一起开卖，对吧？",
        translatedText: null,
        isFinal: true,
        speakerName: null,
        mentionsMe: false,
      },
    ],
    chatMessages: [
      {
        id: "q",
        role: "user",
        text: "刚才那个人说的啥意思？",
        createdMs: now,
        citations: [],
        retrievalQuery: "",
        toolSteps: [],
        isStreaming: false,
      },
      assistant("宽限时间"),
    ],
    dataDir: "C:\\Users\\Demo\\AppData\\Roaming\\Earpiece",
  };
  function audio(running = state.audio.state !== "stopped") {
    const muted = state.settings.muteMicListenOnly;
    return (state.audio = {
      ...state.audio,
      state: !running
        ? "stopped"
        : muted
        ? "recordingSystemOnly"
        : state.settings.systemAudioMode === "off"
        ? "recordingMicOnly"
        : "recordingDualTrack",
      isMutedListenOnly: muted,
      micLevel: running && !muted ? 0.28 : 0,
      systemLevel:
        running && state.settings.systemAudioMode !== "off" ? 0.76 : 0,
    });
  }
  function activate(id: string | null) {
    const p = state.profiles.find((p) => p.id === id);
    state.settings.activeWorkspaceProfileId = p?.id ?? null;
    return (state.activeBrief = p ? brief(p) : null);
  }
  let chatVersion = 0;
  return {
    bootstrap_state: () => state,
    get_timeline_day: ({ day }: { day: string }) => timeline(day),
    update_settings: ({ settings }: { settings: AppSettings }) => {
      state.settings = settings;
      audio();
      return settings;
    },
    save_api_key: ({ apiKey }: { apiKey: string }) =>
      (state.hasApiKey = !!apiKey.trim()),
    delete_api_key: () => {
      state.hasApiKey = false;
      return true;
    },
    test_llm_connection: () => {
      if (!state.hasApiKey && state.settings.llm.preset !== "ollama")
        throw Error("请先保存 API Key");
      return "连接成功（演示）";
    },
    set_recording_mode: ({ mode }: { mode: RecordingMode }) => {
      state.settings.recordingMode = mode;
      return audio();
    },
    toggle_recording: () => audio(state.audio.state === "stopped"),
    set_mute_mic_listen_only: ({ muted }: { muted: boolean }) => {
      state.settings.muteMicListenOnly = muted;
      return audio();
    },
    set_peer_language_mode: ({ mode }: { mode: PeerLanguageMode }) => {
      state.settings.peerLanguageMode = mode;
      state.settings.autoTranslateEnabled = mode !== "chinese";
      return state.settings;
    },
    set_copilot_automation: (
      change: Partial<
        Pick<AppSettings, "autoPromptEnabled" | "autoTranslateEnabled">
      >
    ) => {
      Object.assign(state.settings, change);
      if (
        change.autoTranslateEnabled &&
        state.settings.peerLanguageMode === "chinese"
      )
        state.settings.peerLanguageMode = "bilingualAuto";
      if (
        change.autoPromptEnabled === false &&
        state.insight.lastTriggerReason !== "manualQuery"
      ) {
        state.insight = {
          focus: "",
          subtext: "",
          evidence: null,
          replies: [],
          interjectionCue: "",
          isStreaming: false,
          lastUpdatedMs: Date.now(),
          lastTriggerReason: "",
        };
      }
      return state.settings;
    },
    add_note: (args: {
      day: string;
      text: string;
      conversationStartMs: number | null;
    }) => {
      const note = { ...args, id: next++, createdMs: Date.now() };
      timeline(args.day).notes.push(note);
      return note;
    },
    delete_note: ({ id }: { id: number }) => {
      for (const d of Object.values(days))
        d.notes = d.notes.filter((n) => n.id !== id);
    },
    summarize_conversation: ({
      day,
      conversationStartMs,
    }: {
      day: string;
      conversationStartMs: number;
    }) => {
      const summary = timeline(day).summaries[conversationStartMs];
      summary.updatedMs = Date.now();
      return summary;
    },
    assign_segment_speaker: ({
      segmentId,
      speakerName,
      isSelf,
    }: {
      segmentId: number;
      speakerName: string;
      isSelf: boolean;
    }) => {
      for (const d of Object.values(days))
        for (const c of d.conversations)
          for (const s of c.segments)
            if (s.id === segmentId)
              Object.assign(s, {
                speakerLabel: speakerName,
                speakerId: isSelf ? "self" : speakerName,
                speakerSource: "manual",
              });
    },
    list_todos: ({ includeDone }: { includeDone: boolean }) =>
      state.todos.filter((t) => includeDone || !t.isDone),
    add_manual_todo: (args: NewTodo): UnifiedTodoItem => {
      const t: UnifiedTodoItem = {
        ...args,
        id: String(next++),
        source: "manual",
        isDone: false,
        timeMs: null,
        segmentId: null,
      };
      state.todos.push(t);
      return t;
    },
    toggle_todo: ({ id, source, isDone }: TodoKey & { isDone: boolean }) => {
      const t = state.todos.find((t) => t.id === id && t.source === source);
      if (t) t.isDone = isDone;
      return !!t;
    },
    delete_todo: ({ id, source }: TodoKey) => {
      const before = state.todos.length;
      state.todos = state.todos.filter(
        (t) => t.id !== id || t.source !== source
      );
      return state.todos.length < before;
    },
    search_all: ({ query, limit }: { query: string; limit: number }) => {
      const hits: GlobalSearchHit[] = [];
      for (const d of Object.values(days)) {
        const hit = (
          kind: GlobalSearchHit["kind"],
          title: string,
          snippet: string,
          conversationStartMs: number | null,
          timeMs: number,
          segment: SegmentRecord | null = null
        ) => {
          if (
            [title, snippet, segment?.speakerLabel, segment?.translatedText]
              .join(" ")
              .toLowerCase()
              .includes(query.toLowerCase())
          )
            hits.push({
              id: String(hits.length),
              day: d.day,
              kind,
              title,
              snippet,
              timeMs,
              conversationStartMs,
              segment,
              speakerId: segment?.speakerId ?? null,
              speakerLabel: segment?.speakerLabel ?? null,
            });
        };
        for (const c of d.conversations) {
          const s = d.summaries[c.startMs];
          hit("summary", s.title, s.summary, c.startMs, c.startMs);
          for (const seg of c.segments)
            hit(
              "segment",
              seg.speakerLabel ?? "原话",
              seg.text,
              c.startMs,
              seg.startMs,
              seg
            );
        }
        for (const n of d.notes)
          hit("note", "速记", n.text, n.conversationStartMs, n.createdMs);
        for (const t of state.todos.filter((t) => t.day === d.day))
          hit("todo", t.owner, t.task, t.conversationStartMs, t.timeMs ?? 0);
      }
      return hits.slice(0, limit);
    },
    save_workspace_profile: ({
      profile,
    }: {
      profile: CopilotWorkspaceProfile;
    }) => {
      state.profiles = [
        profile,
        ...state.profiles.filter((p) => p.id !== profile.id),
      ];
      if (profile.id === state.settings.activeWorkspaceProfileId)
        activate(profile.id);
      return brief(profile);
    },
    delete_workspace_profile: ({ profileId }: { profileId: string }) => {
      state.profiles = state.profiles.filter((p) => p.id !== profileId);
      if (profileId === state.settings.activeWorkspaceProfileId) activate(null);
    },
    activate_workspace_profile: ({ profileId }: { profileId: string | null }) =>
      activate(profileId),
    trigger_copilot_query: ({ query }: { query: string }) =>
      (state.insight = {
        ...state.insight,
        focus: query,
        subtext: assistant(query).text,
        lastTriggerReason: "manualQuery",
        lastUpdatedMs: Date.now(),
      }),
    send_agent_chat: async ({ message }: { message: string }) => {
      const version = ++chatVersion;
      const answer = assistant(message);
      state.chatMessages.push({
        ...answer,
        id: crypto.randomUUID(),
        role: "user",
        text: message,
        toolSteps: [],
        citations: [],
      });
      const stream: CopilotChatMessage = {
        ...answer,
        text: "",
        citations: [],
        isStreaming: true,
        toolSteps: [],
      };
      state.chatMessages.push(stream);
      for (const step of answer.toolSteps) {
        stream.toolSteps.push({
          ...step,
          status: "running",
          durationMs: null,
          resultSummary: "",
        });
        publishChat(state.chatMessages);
        await new Promise((resolve) => setTimeout(resolve, 75));
        if (version !== chatVersion) return answer;
        stream.toolSteps[stream.toolSteps.length - 1] = step;
      }
      Object.assign(stream, answer);
      publishChat(state.chatMessages);
      return answer;
    },
    cancel_agent_chat: () => {
      chatVersion++;
      state.chatMessages = state.chatMessages.filter(
        (message) => !message.isStreaming
      );
      publishChat(state.chatMessages);
    },
    clear_agent_chat: () => {
      chatVersion++;
      state.chatMessages = [];
    },
    download_sensevoice_model: (): LocalModelStatus =>
      (state.senseVoiceStatus = ready),
    delete_sensevoice_model: (): LocalModelStatus =>
      (state.senseVoiceStatus = { state: "notDownloaded" }),
    download_voiceprint_model: (): LocalModelStatus =>
      (state.voiceprintStatus = ready),
    enroll_self_voice: () => (state.selfVoiceEnrolled = true),
    export_agent_skill: ({
      destinationDir,
      customMarkdown,
    }: {
      destinationDir: string | null;
      customMarkdown: string | null;
    }) => {
      const directory = destinationDir || state.dataDir + "\\earpiece";
      state.settings.customSkillMarkdown = customMarkdown;
      return {
        directory,
        skillMarkdownPath: directory + "\\SKILL.md",
        readerScriptPath: directory + "\\scripts\\earpiece_read.py",
      };
    },
    check_for_updates: (): UpdateCheckResult => ({
      currentVersion: "0.2.0",
      latestVersion: "0.2.0",
      hasUpdate: false,
      releaseUrl: "https://github.com/vibeinging/Earpiece/releases",
      downloadUrl: null,
      notes: "",
    }),
    toggle_window: ({ label }: { label: string }) => {
      window.dispatchEvent(new CustomEvent("demo-window", { detail: label }));
      return true;
    },
    set_stealth_protection: ({ enabled }: { enabled: boolean }) => {
      state.settings.stealthExcludeFromCapture = enabled;
      return state.stealthStatus;
    },
    retry_chunk_transcription: (_args: { chunkId: number }): void => {
      throw new Error("演示记录未附原声");
    },
    get_chunk_audio_path: (_args: { chunkId: number }): string | null => null,
    quit_app: () => {
      audio(false);
      window.dispatchEvent(new CustomEvent("demo-window", { detail: "main" }));
    },
  };
}
type Commands = ReturnType<typeof createDemo>;
let demo: Commands | undefined;
export function resetDemo() {
  demo = undefined;
}
export async function call<K extends keyof Commands>(
  name: K,
  ...args: Parameters<Commands[K]>
): Promise<Awaited<ReturnType<Commands[K]>>> {
  if (native) return invoke<Awaited<ReturnType<Commands[K]>>>(name, args[0]);
  demo ??= createDemo();
  const fn = demo[name] as (
    ...args: Parameters<Commands[K]>
  ) => ReturnType<Commands[K]>;
  return structuredClone(await fn(...structuredClone(args)));
}
