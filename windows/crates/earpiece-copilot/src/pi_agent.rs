use crate::{prefix, LlmAssistantTurn, LlmChatMessage, LlmClient, LlmToolCall, LlmToolDefinition};
use earpiece_types::*;
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{io::AsyncReadExt, process::Command};

#[derive(Debug, Clone)]
pub enum PiAgentEvent {
    TextDelta(String),
    ToolStarted(CopilotToolStep),
    ToolFinished(CopilotToolStep),
    TodosChanged,
}
#[derive(Debug, Clone, Default)]
pub struct PiToolExecutionResult {
    pub content: String,
    pub citations: Vec<String>,
    pub is_error: bool,
    pub todos_changed: bool,
}
#[derive(Debug, Clone)]
pub struct PiAgentRunResult {
    pub text: String,
    pub messages: Vec<LlmChatMessage>,
    pub citations: Vec<String>,
    pub tool_steps: Vec<CopilotToolStep>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PiAgentTool {
    Read,
    Grep,
    Find,
    Ls,
    Git,
    SearchMeetings,
    ReadMeeting,
    ManageTodos,
}
const TOOLS: [PiAgentTool; 8] = [
    PiAgentTool::Read,
    PiAgentTool::Grep,
    PiAgentTool::Find,
    PiAgentTool::Ls,
    PiAgentTool::Git,
    PiAgentTool::SearchMeetings,
    PiAgentTool::ReadMeeting,
    PiAgentTool::ManageTodos,
];
impl PiAgentTool {
    pub fn name(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Grep => "grep",
            Self::Find => "find",
            Self::Ls => "ls",
            Self::Git => "git",
            Self::SearchMeetings => "search_meetings",
            Self::ReadMeeting => "read_meeting",
            Self::ManageTodos => "manage_todos",
        }
    }
    pub fn definition(self) -> LlmToolDefinition {
        let string = json!({"type":"string"});
        let int = json!({"type":"integer"});
        let boolean = json!({"type":"boolean"});
        let (description,properties,required)=match self{
            Self::Read=>("按行读取工作区文件，offset 从 1 开始",json!({"path":string,"offset":int,"limit":int}),vec!["path"]),
            Self::Grep=>("搜索工作区文本",json!({"pattern":string,"path":string,"glob":string,"ignoreCase":boolean,"literal":boolean,"limit":int}),vec!["pattern"]),
            Self::Find=>("按 glob 查找文件",json!({"pattern":string,"path":string,"limit":int}),vec!["pattern"]),
            Self::Ls=>("列出目录",json!({"path":string,"limit":int}),vec![]),
            Self::Git=>("只读 Git。可选参数仅支持 --stat、--oneline、--cached、-n 数量或提交哈希，按子命令使用",json!({"subcommand":{"type":"string","enum":["status","log","diff","show","branch"]},"args":{"type":"array","items":string}}),vec!["subcommand"]),
            Self::SearchMeetings=>("检索历史会议",json!({"query":string,"limit":int}),vec!["query"]),
            Self::ReadMeeting=>("读取指定日期的会议原文，offset 从 1 开始",json!({"day":string,"conversation_start_ms":int,"offset":int,"limit":int}),vec!["day"]),
            Self::ManageTodos=>("管理待办。仅在用户明确要求时写入。修改或删除前先 list 获取 id 和 source，toggle 要传 is_done",json!({
                "action":{"type":"string","enum":["list","add","toggle","delete"]},"status":{"type":"string","enum":["open","done","all"]},
                "task":string,"owner":string,"day":string,"source_title":string,"conversation_start_ms":int,"id":string,
                "source":{"type":"string","enum":["ai","manual"]},"is_done":boolean}),vec!["action"])
        };
        LlmToolDefinition {
            name: self.name().into(),
            description: description.into(),
            parameters: json!({"type":"object","properties":properties,"required":required,"additionalProperties":false}),
        }
    }
}
fn invalid(msg: &str) -> EarpieceError {
    EarpieceError::InvalidArgument(msg.into())
}
fn optional<'a>(a: &'a Value, k: &str) -> Option<&'a str> {
    a[k].as_str().map(str::trim).filter(|v| !v.is_empty())
}
fn required<'a>(a: &'a Value, k: &str) -> Result<&'a str> {
    optional(a, k).ok_or_else(|| invalid(&format!("缺少 {k}")))
}
fn number(a: &Value, k: &str, default: usize, max: usize) -> usize {
    a[k].as_u64()
        .map_or(default, |v| v.clamp(1, max as u64) as usize)
}
fn day(value: &str) -> Result<&str> {
    chrono::NaiveDate::parse_from_str(value, "%Y-%m-%d")
        .map_err(|_| invalid("日期应为 YYYY-MM-DD"))?;
    Ok(value)
}
pub(crate) fn safe_path(path: &str) -> bool {
    !path.is_empty()
        && !path.starts_with(['/', '\\'])
        && !path.contains([':', '\0'])
        && path.split(['/', '\\']).all(|part| {
            let p = part.trim_end_matches([' ', '.']).to_ascii_lowercase();
            part == "."
                || (!p.is_empty()
                    && !p.starts_with(".env")
                    && !p.starts_with("id_rsa")
                    && !p.contains("secret")
                    && !matches!(
                        p.as_str(),
                        ".git"
                            | ".ssh"
                            | ".aws"
                            | ".venv"
                            | "node_modules"
                            | "target"
                            | "dist"
                            | "build"
                            | "__pycache__"
                    )
                    && ![".pem", ".key", ".p12", ".pfx"]
                        .iter()
                        .any(|ext| p.ends_with(ext)))
        })
}

#[derive(Clone)]
pub struct PiAgentToolRegistry {
    workspace: Arc<dyn WorkspaceProvider>,
    store: Option<Arc<dyn MeetingStoreProvider>>,
    pinned: Vec<String>,
}
impl PiAgentToolRegistry {
    pub fn new(
        workspace: Arc<dyn WorkspaceProvider>,
        store: Option<Arc<dyn MeetingStoreProvider>>,
        pinned_meeting_keys: Vec<String>,
    ) -> Self {
        Self {
            workspace,
            store,
            pinned: pinned_meeting_keys,
        }
    }
    pub fn definitions(&self) -> Vec<LlmToolDefinition> {
        TOOLS.iter().map(|t| t.definition()).collect()
    }
    pub async fn execute(&self, call: &LlmToolCall) -> PiToolExecutionResult {
        match self.dispatch(call).await {
            Ok(mut r) => {
                if r.content.chars().count() > 16000 {
                    r.content = format!("{}\n[已截断，请缩小范围]", prefix(&r.content, 16000))
                }
                r
            }
            Err(e) => PiToolExecutionResult {
                content: format!("Error: {}", prefix(&e.to_string(), 500)),
                is_error: true,
                ..Default::default()
            },
        }
    }
    async fn dispatch(&self, call: &LlmToolCall) -> Result<PiToolExecutionResult> {
        let tool = TOOLS
            .into_iter()
            .find(|t| t.name() == call.name)
            .ok_or_else(|| invalid("未知工具"))?;
        let args: Value = serde_json::from_str(&call.arguments)?;
        if !args.is_object() {
            return Err(invalid("工具参数必须为 JSON 对象"));
        }
        if tool == PiAgentTool::Git {
            let root = self
                .workspace
                .primary_root()
                .ok_or_else(|| invalid("没有工作区"))?;
            let content = tokio::time::timeout(Duration::from_secs(10), git(&root, &args))
                .await
                .map_err(|_| invalid("Git 超时"))??;
            return Ok(PiToolExecutionResult {
                content,
                ..Default::default()
            });
        }
        let registry = self.clone();
        tokio::task::spawn_blocking(move || registry.local(tool, &args))
            .await
            .map_err(|_| invalid("本地工具运行失败"))?
    }
    fn local(&self, tool: PiAgentTool, a: &Value) -> Result<PiToolExecutionResult> {
        let mut r = PiToolExecutionResult::default();
        let path = optional(a, "path");
        if path.is_some_and(|p| !safe_path(p)) {
            return Err(invalid("路径不可访问"));
        }
        let limit = |n| number(a, "limit", n, 500);
        let store = || self.store.as_deref().ok_or_else(|| invalid("未连接会议库"));
        let start = || {
            a.get("conversation_start_ms")
                .map(|v| v.as_i64().ok_or_else(|| invalid("无效会议时间")))
                .transpose()
        };
        r.content = match tool {
            PiAgentTool::Read => {
                let file = self.workspace.read_lines(
                    required(a, "path")?,
                    number(a, "offset", 1, 10_000_000),
                    limit(200),
                )?;
                r.citations.push(file.citation.clone());
                serde_json::to_string(&file)?
            }
            PiAgentTool::Grep => {
                let mut matches = self.workspace.grep(
                    required(a, "pattern")?,
                    path,
                    optional(a, "glob"),
                    a["ignoreCase"].as_bool().unwrap_or(false),
                    a["literal"].as_bool().unwrap_or(false),
                    limit(100),
                )?;
                matches.retain(|m| safe_path(&m.relative_path));
                r.citations = matches
                    .iter()
                    .take(10)
                    .map(|m| format!("{}:{}", m.relative_path, m.line_number))
                    .collect();
                serde_json::to_string(&matches)?
            }
            PiAgentTool::Find => {
                let mut files =
                    self.workspace
                        .find_files(required(a, "pattern")?, path, limit(200))?;
                files.retain(|p| safe_path(p));
                serde_json::to_string(&files)?
            }
            PiAgentTool::Ls => {
                let mut entries = self.workspace.list_dir(path, limit(500))?;
                entries.retain(|e| safe_path(&e.name));
                serde_json::to_string(&entries)?
            }
            PiAgentTool::SearchMeetings => {
                let hits = store()?.search_historical_meetings(
                    required(a, "query")?,
                    &self.pinned,
                    limit(8).min(25),
                )?;
                r.citations = hits.iter().map(|h| h.citation.clone()).collect();
                serde_json::to_string(&hits)?
            }
            PiAgentTool::ReadMeeting => {
                let date = day(required(a, "day")?)?;
                let ms = start()?;
                let transcript = store()?.read_meeting_transcript(date, ms, 240_000)?;
                r.citations
                    .push(ms.map_or_else(|| date.into(), |m| format!("{date}#{m}")));
                transcript
                    .lines()
                    .skip(number(a, "offset", 1, 240_000) - 1)
                    .take(limit(150))
                    .collect::<Vec<_>>()
                    .join("\n")
            }
            PiAgentTool::ManageTodos => {
                let db = store()?;
                match required(a, "action")? {
                    "list" => {
                        let status = optional(a, "status").unwrap_or("open");
                        let mut items = db.list_unified_todos(status != "open", 500)?;
                        if status == "done" {
                            items.retain(|i| i.is_done)
                        }
                        serde_json::to_string(&items)?
                    }
                    "add" => {
                        let todo = ManualTodoRecord {
                            id: uuid::Uuid::new_v4().to_string(),
                            task: required(a, "task")?.into(),
                            owner: optional(a, "owner").unwrap_or("我").into(),
                            day: optional(a, "day")
                                .map(day)
                                .transpose()?
                                .map(String::from)
                                .unwrap_or_else(today_day_key),
                            created_ms: now_ms(),
                            is_done: false,
                            source_title: optional(a, "source_title").map(String::from),
                            conversation_start_ms: start()?,
                        };
                        let added = db.add_manual_todo(todo)?;
                        r.todos_changed = true;
                        serde_json::to_string(&added)?
                    }
                    action @ ("delete" | "toggle") => {
                        let source = required(a, "source")?;
                        if !matches!(source, "manual" | "ai") {
                            return Err(invalid("无效待办来源"));
                        }
                        let id = required(a, "id")?;
                        let changed = if action == "delete" {
                            db.delete_todo(id, source)?
                        } else {
                            db.toggle_todo(
                                id,
                                source,
                                a["is_done"]
                                    .as_bool()
                                    .ok_or_else(|| invalid("缺少 is_done"))?,
                            )?
                        };
                        if !changed {
                            return Err(invalid("未找到待办或没有变化"));
                        }
                        r.todos_changed = true;
                        "已更新".into()
                    }
                    _ => return Err(invalid("未知待办操作")),
                }
            }
            PiAgentTool::Git => return Err(invalid("Git 需要异步执行")),
        };
        Ok(r)
    }
}

// No shell, free-form revisions, output files, custom formatters or branch mutations.
fn git_args(a: &Value) -> Result<Vec<String>> {
    let sub = required(a, "subcommand")?;
    let mut args = vec![sub.into()];
    match sub {
        "branch" => args.push("--list".into()),
        "status" => args.extend(["--short".into(), "--ignore-submodules=all".into()]),
        "log" | "diff" | "show" => {
            args.extend([
                "--no-ext-diff".into(),
                "--no-textconv".into(),
                "--no-renames".into(),
            ]);
            if sub == "log" {
                args.push("-20".into())
            }
            if sub == "show" {
                args.push("--format=short".into())
            }
        }
        _ => return Err(invalid("不支持该 Git 子命令")),
    }
    let extras = a
        .get("args")
        .map(|v| v.as_array().ok_or_else(|| invalid("args 必须为数组")))
        .transpose()?;
    let mut iter = extras.into_iter().flatten();
    while let Some(arg) = iter.next() {
        let s = arg.as_str().ok_or_else(|| invalid("无效 Git 参数"))?;
        match (sub, s) {
            ("log", "-n") => {
                let n = iter
                    .next()
                    .and_then(Value::as_str)
                    .and_then(|s| s.parse::<u8>().ok())
                    .filter(|n| (1..=50).contains(n))
                    .ok_or_else(|| invalid("无效条数"))?;
                args.push(format!("-{n}"));
                continue;
            }
            ("log" | "show", "--oneline")
            | ("diff", "--cached")
            | ("log" | "diff" | "show", "--stat") => {}
            ("show" | "diff" | "log", hash)
                if (7..=64).contains(&hash.len())
                    && hash.bytes().all(|b| b.is_ascii_hexdigit()) =>
            {
                // A bare blob passed to show would bypass all path exclusions.
                args.push(format!("{hash}^{{commit}}"));
                continue;
            }
            _ => return Err(invalid("不支持该 Git 参数")),
        }
        args.push(s.into());
    }
    if sub != "branch" {
        args.extend(["--".into(), ".".into()]);
        for pattern in [
            ".env*", "*.pem", "*.key", "*.p12", "*.pfx", "id_rsa*", "*secret*", ".ssh", ".aws",
        ] {
            args.push(format!(":(exclude,icase,glob)**/{pattern}"));
            args.push(format!(":(exclude,icase,glob)**/{pattern}/**"));
        }
    }
    Ok(args)
}
async fn git(root: &str, a: &Value) -> Result<String> {
    let args = git_args(a)?;
    let mut cmd = Command::new("git");
    cmd.current_dir(root)
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .args([
            "--no-pager",
            "-c",
            "core.fsmonitor=false",
            "-c",
            "log.showSignature=false",
        ])
        .args(args)
        .kill_on_drop(true)
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped());
    let mut child = cmd.spawn()?;
    let mut bytes = vec![];
    child
        .stdout
        .take()
        .ok_or_else(|| invalid("无法读取 Git 输出"))?
        .take(65536)
        .read_to_end(&mut bytes)
        .await?;
    if bytes.len() == 65536 {
        child.kill().await?;
        bytes.extend_from_slice("\n[已截断]".as_bytes())
    } else if !child.wait().await?.success() {
        return Err(invalid("Git 命令失败，请检查仓库和参数"));
    }
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

pub struct PiAgentLoop {
    client: LlmClient,
    tools: PiAgentToolRegistry,
    pub max_turns: Option<usize>,
}
impl PiAgentLoop {
    pub fn new(client: LlmClient, tools: PiAgentToolRegistry) -> Self {
        Self {
            client,
            tools,
            max_turns: None,
        }
    }
    pub async fn run(
        &self,
        mut messages: Vec<LlmChatMessage>,
        mut emit: impl FnMut(PiAgentEvent) + Send,
    ) -> Result<PiAgentRunResult> {
        let definitions = self.tools.definitions();
        let mut steps = Vec::new();
        let mut citations = Vec::new();
        let mut seen = HashSet::new();
        for index in 0usize.. {
            if self.max_turns.is_some_and(|n| index >= n) {
                return Err(invalid("已达到工具调用轮数上限"));
            }
            let LlmAssistantTurn {
                content,
                mut tool_calls,
                finish_reason,
            } = self
                .client
                .stream_agent_turn(&messages, &definitions, &mut |d| {
                    emit(PiAgentEvent::TextDelta(d.into()))
                })
                .await?;
            let truncated = finish_reason
                .as_deref()
                .is_some_and(|r| r.eq_ignore_ascii_case("length"));
            for call in &mut tool_calls {
                if call.id.is_empty() {
                    call.id = uuid::Uuid::new_v4().to_string()
                }
            }
            messages.push(LlmChatMessage {
                tool_calls: tool_calls.clone(),
                ..LlmChatMessage::new("assistant", &content)
            });
            if tool_calls.is_empty() {
                if content.trim().is_empty() {
                    return Err(invalid("模型未返回答复"));
                }
                return Ok(PiAgentRunResult {
                    text: content,
                    messages,
                    citations,
                    tool_steps: steps,
                });
            }
            for call in tool_calls {
                let mut step = CopilotToolStep {
                    id: call.id.clone(),
                    tool_name: call.name.clone(),
                    argument_summary: prefix(&call.arguments, 120).into(),
                    result_summary: String::new(),
                    status: CopilotToolStepStatus::Running,
                    duration_ms: None,
                };
                emit(PiAgentEvent::ToolStarted(step.clone()));
                // Give a stop request from the progress callback a chance to
                // cancel the loop before dispatching a potentially mutating tool.
                tokio::task::yield_now().await;
                let start = Instant::now();
                let result = if truncated {
                    PiToolExecutionResult {
                        content: "Error: finish_reason=length. Arguments may be truncated. No tool executed. Retry with shorter arguments or fewer calls.".into(),
                        is_error: true,
                        ..Default::default()
                    }
                } else if !seen.insert(call.id.clone()) {
                    PiToolExecutionResult {
                        content: "Error: duplicate tool call id".into(),
                        is_error: true,
                        ..Default::default()
                    }
                } else {
                    self.tools.execute(&call).await
                };
                step.duration_ms = Some(start.elapsed().as_millis() as i64);
                step.result_summary = prefix(&result.content, 180).into();
                step.status = if result.is_error {
                    CopilotToolStepStatus::Error
                } else {
                    CopilotToolStepStatus::Succeeded
                };
                emit(PiAgentEvent::ToolFinished(step.clone()));
                steps.push(step);
                if result.todos_changed {
                    emit(PiAgentEvent::TodosChanged)
                }
                for source in result.citations {
                    if !citations.contains(&source) {
                        citations.push(source)
                    }
                }
                messages.push(LlmChatMessage {
                    tool_call_id: Some(call.id),
                    ..LlmChatMessage::new("tool", result.content)
                });
            }
        }
        unreachable!()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn restrict_git_and_files() {
        for p in [
            "../x",
            "C:\\x",
            "/x",
            "a/.env.local",
            "a\\a.PeM",
            "id_rsa.pub",
            "SeCreT.txt",
            "x.key.",
            "a/.git/config",
        ] {
            assert!(!safe_path(p), "{p}")
        }
        assert!(safe_path("./src/main.rs"));
        for (sub, arg) in [
            ("branch", "-D"),
            ("branch", "new"),
            ("diff", "--output=x"),
            ("show", "HEAD:.env"),
            ("log", "--exec"),
            ("reset", "--hard"),
        ] {
            assert!(git_args(&json!({"subcommand":sub,"args":[arg]})).is_err())
        }
        for sub in ["status", "branch", "show", "log", "diff"] {
            assert!(git_args(&json!({"subcommand":sub})).is_ok())
        }
    }
}
