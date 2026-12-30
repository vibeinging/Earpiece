//! Streaming LLM client, real-time meeting copilot, live translation, and Mini-Pi agent loop.
pub use earpiece_types::*;

mod detector;
mod engine;
mod llm;
mod pi_agent;
mod stream_parser;
mod translation;

pub use detector::{detect_mentions_me, CopilotTriggerKind, QuestionAndClaimDetector};
pub use engine::MeetingCopilotEngine;
pub use llm::{
    HttpLlmTransport, LlmAssistantTurn, LlmChatMessage, LlmClient, LlmToolCall, LlmToolDefinition,
    LlmTransport,
};
pub use pi_agent::{
    PiAgentEvent, PiAgentLoop, PiAgentRunResult, PiAgentTool, PiAgentToolRegistry,
    PiToolExecutionResult,
};
pub use stream_parser::CopilotStreamParser;
pub use translation::LiveTranslationService;

fn prefix(s: &str, n: usize) -> &str {
    s.char_indices().nth(n).map_or(s, |(i, _)| &s[..i])
}
fn suffix(s: &str, n: usize) -> &str {
    s.char_indices()
        .rev()
        .nth(n)
        .map_or(s, |(i, c)| &s[i + c.len_utf8()..])
}

#[cfg(test)]
mod integration_tests {
    use super::*;
    use parking_lot::Mutex;
    use serde_json::{json, Value};
    use std::{collections::VecDeque, sync::Arc};
    use tokio::sync::Notify;

    #[derive(Default)]
    struct Local {
        reads: Mutex<Vec<String>>,
        todos: Mutex<Vec<ManualTodoRecord>>,
    }
    impl WorkspaceProvider for Local {
        fn current_brief(&self) -> Option<WorkspaceBrief> {
            None
        }
        fn search_workspace(&self, _: &str, _: usize) -> Vec<WorkspaceSearchHit> {
            vec![]
        }
        fn primary_root(&self) -> Option<String> {
            Some("demo".into())
        }
        fn read_lines(&self, path: &str, _: usize, _: usize) -> Result<FileReadResult> {
            self.reads.lock().push(path.into());
            Ok(FileReadResult {
                output: "example".into(),
                citation: "src:1".into(),
                total_lines: 1,
                truncated: false,
            })
        }
        fn grep(
            &self,
            _: &str,
            _: Option<&str>,
            _: Option<&str>,
            _: bool,
            _: bool,
            _: usize,
        ) -> Result<Vec<GrepMatch>> {
            Ok(vec![GrepMatch {
                relative_path: "src/lib.rs".into(),
                line_number: 1,
                line: "example".into(),
            }])
        }
        fn find_files(&self, _: &str, _: Option<&str>, _: usize) -> Result<Vec<String>> {
            Ok(vec!["src/lib.rs".into(), ".env".into()])
        }
        fn list_dir(&self, _: Option<&str>, _: usize) -> Result<Vec<DirEntrySummary>> {
            Ok(vec![])
        }
    }
    impl MeetingStoreProvider for Local {
        fn search_historical_meetings(
            &self,
            _: &str,
            pins: &[String],
            _: usize,
        ) -> Result<Vec<HistoricalMeetingHit>> {
            Ok(vec![HistoricalMeetingHit {
                id: "1".into(),
                day: "2026-12-29".into(),
                conversation_start_ms: 1,
                time_ms: 1,
                title: "例会".into(),
                snippet: "历史依据".into(),
                score: 1.,
                citation: pins.join(","),
            }])
        }
        fn read_meeting_transcript(&self, _: &str, _: Option<i64>, _: usize) -> Result<String> {
            Ok("第一行\n第二行".into())
        }
        fn list_unified_todos(&self, _: bool, _: usize) -> Result<Vec<UnifiedTodoItem>> {
            Ok(vec![])
        }
        fn add_manual_todo(&self, t: ManualTodoRecord) -> Result<ManualTodoRecord> {
            self.todos.lock().push(t.clone());
            Ok(t)
        }
        fn toggle_todo(&self, id: &str, source: &str, done: bool) -> Result<bool> {
            if let Some(t) = self
                .todos
                .lock()
                .iter_mut()
                .find(|t| t.id == id && source == "manual")
            {
                t.is_done = done;
                return Ok(true);
            }
            Ok(false)
        }
        fn delete_todo(&self, id: &str, _: &str) -> Result<bool> {
            self.todos.lock().retain(|t| t.id != id);
            Ok(true)
        }
    }
    #[derive(Default)]
    struct Mock {
        turns: Mutex<VecDeque<LlmAssistantTurn>>,
        requests: Mutex<Vec<Value>>,
        started: Notify,
    }
    impl Mock {
        fn reply(&self, text: &str) {
            self.turns.lock().push_back(LlmAssistantTurn {
                content: text.into(),
                finish_reason: Some("stop".into()),
                ..Default::default()
            });
        }
    }
    #[async_trait::async_trait]
    impl LlmTransport for Mock {
        async fn stream(
            &self,
            _: &str,
            _: Option<&str>,
            body: Value,
            cb: &mut (dyn FnMut(&str) + Send),
        ) -> Result<LlmAssistantTurn> {
            self.requests.lock().push(body);
            let reply = self.turns.lock().pop_front();
            self.started.notify_one();
            tokio::task::yield_now().await;
            let Some(reply) = reply else {
                return std::future::pending().await;
            };
            for part in reply.content.split_inclusive(' ') {
                cb(part)
            }
            Ok(reply)
        }
    }
    fn settings() -> LlmSettings {
        LlmSettings {
            enabled: true,
            base_url: "http://localhost:11434/v1".into(),
            copilot_model: "fast".into(),
            ..Default::default()
        }
    }
    fn engine(mock: Arc<Mock>) -> MeetingCopilotEngine {
        let local = Arc::new(Local::default());
        let e = MeetingCopilotEngine::new(local.clone(), Some(local), mock);
        e.configure(
            None,
            "开发".into(),
            PeerLanguageMode::English,
            settings(),
            None,
            vec!["pin".into()],
        );
        e
    }
    fn call(name: &str, args: Value) -> LlmToolCall {
        LlmToolCall {
            id: uuid::Uuid::new_v4().to_string(),
            name: name.into(),
            arguments: args.to_string(),
        }
    }
    #[tokio::test]
    async fn length_skips_even_valid_writes_and_errors_return_to_model() {
        let mock = Arc::new(Mock::default());
        let local = Arc::new(Local::default());
        let tools = PiAgentToolRegistry::new(local.clone(), Some(local.clone()), vec![]);
        let write = call("manage_todos", json!({"action":"add","task":"不可执行"}));
        for (reason, tool_calls) in [
            ("length", vec![write, call("read", json!({"path":"a"}))]),
            ("tool_calls", vec![call("unknown", json!({}))]),
            ("tool_calls", vec![call("read", json!({"path":"src"}))]),
        ] {
            mock.turns.lock().push_back(LlmAssistantTurn {
                tool_calls,
                finish_reason: Some(reason.into()),
                ..Default::default()
            });
        }
        mock.reply("已核实");
        let agent = PiAgentLoop::new(LlmClient::new(settings(), None, mock.clone()), tools);
        let result = agent
            .run(vec![LlmChatMessage::new("user", "查代码")], |_| {})
            .await
            .unwrap();
        assert_eq!(result.text, "已核实");
        assert_eq!(result.citations, ["src:1"]);
        assert!(local.todos.lock().is_empty());
        assert_eq!(*local.reads.lock(), ["src"]);
        let requests = mock.requests.lock();
        assert_eq!(requests[0]["tools"].as_array().unwrap().len(), 8);
        for i in [2, 3] {
            let msg = &requests[1]["messages"][i as usize];
            assert!(msg["content"]
                .as_str()
                .unwrap()
                .contains("finish_reason=length"));
            assert_eq!(
                msg["tool_call_id"],
                requests[1]["messages"][1]["tool_calls"][i as usize - 2]["id"]
            );
        }
        assert!(requests[2]["messages"][5]["content"]
            .as_str()
            .unwrap()
            .starts_with("Error:"));
    }
    #[tokio::test]
    async fn provider_tools_and_todo_lifecycle() {
        let local = Arc::new(Local::default());
        let registry =
            PiAgentToolRegistry::new(local.clone(), Some(local.clone()), vec!["pin".into()]);
        for (name, args, expected) in [
            ("ls", json!({}), "[]"),
            ("grep", json!({"pattern":"example"}), "example"),
            ("find", json!({"pattern":"*"}), "src/lib.rs"),
            ("search_meetings", json!({"query":"q"}), "pin"),
            (
                "read_meeting",
                json!({"day":"2026-12-29","offset":2}),
                "第二行",
            ),
            ("manage_todos", json!({"action":"list"}), "[]"),
            (
                "manage_todos",
                json!({"action":"add","task":"回访"}),
                "回访",
            ),
        ] {
            let result = registry.execute(&call(name, args)).await;
            assert!(
                !result.is_error
                    && result.content.contains(expected)
                    && !result.content.contains(".env"),
                "{result:?}"
            );
        }
        let id = local.todos.lock()[0].id.clone();
        for action in ["toggle", "delete"] {
            let result = registry
                .execute(&call(
                    "manage_todos",
                    json!({"action":action,"id":id,"is_done":true,"source":"manual"}),
                ))
                .await;
            assert!(result.todos_changed);
            if action == "toggle" {
                assert!(local.todos.lock()[0].is_done)
            }
        }
        assert!(local.todos.lock().is_empty());
        assert!(
            registry
                .execute(&call("read", json!({"path":"../a"})))
                .await
                .is_error
        );
        assert!(local.reads.lock().is_empty());
    }
    #[tokio::test]
    async fn concurrent_translation_single_request() {
        let mock = Arc::new(Mock::default());
        mock.reply("翻译 结果");
        let service = LiveTranslationService::new(mock.clone());
        let cfg = settings();
        let request = || service.translate_if_needed(" Hello ", &[], None, &cfg, None, false, None);
        let (a, b) = tokio::join!(request(), request());
        assert_eq!(a.as_deref(), Some("翻译 结果"));
        assert_eq!(a, b);
        assert_eq!(request().await, a);
        assert_eq!(mock.requests.lock().len(), 1);
        service.clear_cache();
        assert!(service.cached_translation("Hello").is_none());
    }
    fn turn(i: i64) -> CopilotTurn {
        CopilotTurn {
            id: i.to_string(),
            start_ms: i * 1000,
            role: CopilotTurnRole::Me,
            text: format!("发言{i}。"),
            translated_text: None,
            is_final: true,
            speaker_name: None,
            mentions_me: false,
        }
    }
    #[tokio::test]
    async fn resetting_translation_discards_queued_and_running_results() {
        let mock = Arc::new(Mock::default());
        let service = LiveTranslationService::new(mock.clone());
        let queued = service.subscribe_resets();
        let cfg = settings();
        let translate = || service.translate_if_needed("Hello", &[], None, &cfg, None, false, None);
        let (result, ()) = tokio::join!(translate(), async {
            mock.started.notified().await;
            service.clear_cache();
        });
        assert!(result.is_none() && queued.has_changed().unwrap());
        assert!(service.cached_translation("Hello").is_none());
        mock.reply("你好");
        assert_eq!(translate().await.as_deref(), Some("你好"));
        assert_eq!(mock.requests.lock().len(), 2);
    }

    #[tokio::test]
    async fn paused_automatic_prompts_keep_context_for_manual_queries_only() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        e.set_auto_prompt_enabled(false);
        for i in 0..25 {
            let question = CopilotTurn {
                role: CopilotTurnRole::Peer,
                text: format!("客户问题{i}？"),
                ..turn(i)
            };
            e.ingest_turn(question, |_| panic!("unexpected automatic lookup"))
                .await;
        }
        tokio::task::yield_now().await;
        assert!(mock.requests.lock().is_empty());
        mock.reply("[FOCUS]手动查询");
        let answer = e.trigger_manual_query("刚才的问题", |_| {}).await;
        assert_eq!(answer.focus, "手动查询");
        assert_eq!(answer.last_trigger_reason, "manualQuery");
        assert!(mock.requests.lock()[0]["messages"][1]["content"]
            .as_str()
            .unwrap()
            .contains("客户问题24？"));
        e.set_auto_prompt_enabled(true);
        e.ingest_turn(turn(26), |_| {}).await;
        tokio::task::yield_now().await;
        assert_eq!(mock.requests.lock().len(), 1, "no deferred compression");
    }

    #[tokio::test]
    async fn resumed_prompts_exclude_paused_dialogue_even_after_late_corrections() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        let peer = |id, text: &str| CopilotTurn {
            role: CopilotTurnRole::Peer,
            text: text.into(),
            ..turn(id)
        };
        e.ingest_turn(peer(1, "前段话题"), |_| panic!()).await;
        e.set_auto_prompt_enabled(false);
        e.ingest_turn(peer(2, "内部预算"), |_| panic!()).await;
        let mut paused = peer(3, "暂停片段");
        e.ingest_turn(paused.clone(), |_| panic!()).await;
        e.set_auto_prompt_enabled(true);
        // Without the boundary the three consecutive turns would trigger
        // the long-monologue detector, even though this is the first new one.
        let mut current = peer(4, "门店计划");
        e.ingest_turn(current.clone(), |_| panic!("old monologue"))
            .await;
        paused.mentions_me = true;
        paused.translated_text = Some("迟到的译文".into());
        e.ingest_turn(paused, |_| panic!("old mention")).await;
        assert!(mock.requests.lock().is_empty());

        mock.reply("[FOCUS]点名");
        current.mentions_me = true;
        e.ingest_turn(current, |_| {}).await;
        mock.reply("[FOCUS]门店日期");
        e.ingest_turn(peer(5, "哪天开始？"), |_| {}).await;
        mock.reply("[FOCUS]手动回顾");
        e.trigger_manual_query("回顾", |_| {}).await;
        let requests = mock.requests.lock();
        let body = |i: usize| requests[i]["messages"][1]["content"].as_str().unwrap();
        for i in [0, 1] {
            assert!(body(i).contains("门店计划"));
            for old in ["前段话题", "内部预算", "暂停片段", "迟到的译文"] {
                assert!(!body(i).contains(old));
                assert!(body(2).contains(old));
            }
        }
        assert!(body(0).ends_with("当前问题：门店计划"));
        assert!(body(1).ends_with("当前问题：门店计划 哪天开始？"));
    }

    #[tokio::test]
    async fn pause_cancels_automatic_requests_and_does_not_replay_old_turns() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        let generation = e.prompt_generation();
        let question = |i| CopilotTurn {
            role: CopilotTurnRole::Peer,
            text: "店长培训需要多久？".into(),
            ..turn(i)
        };
        let other = e.clone();
        let run = tokio::spawn(async move { other.ingest_turn(question(1), |_| {}).await });
        mock.started.notified().await;
        assert!(e.current_snapshot().is_streaming);
        e.set_auto_prompt_enabled(false);
        e.set_auto_prompt_enabled(true);
        let result = tokio::time::timeout(std::time::Duration::from_secs(2), run)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result, CopilotInsightSnapshot::default());
        e.ingest_turn_at(generation, question(2), |_| panic!("stale turn"))
            .await;
        assert_eq!(mock.requests.lock().len(), 1);
        mock.reply("[FOCUS]新问题");
        assert_eq!(e.ingest_turn(question(3), |_| {}).await.focus, "新问题");
        e.set_auto_prompt_enabled(false);
        assert_eq!(e.current_snapshot(), CopilotInsightSnapshot::default());
    }

    #[tokio::test]
    async fn pause_and_language_changes_preserve_manual_lookup_and_chat() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        mock.reply("[FOCUS]手动问题");
        let result = e
            .trigger_manual_query("上一句", |s| {
                if !s.active_search_status.is_empty() {
                    e.set_auto_prompt_enabled(false);
                    e.configure(
                        None,
                        "开发".into(),
                        PeerLanguageMode::BilingualAuto,
                        settings(),
                        None,
                        vec!["pin".into()],
                    );
                }
            })
            .await;
        assert_eq!(result.focus, "手动问题");
        mock.reply("继续回答");
        let answer = e
            .send_chat_message("继续", |_| {
                e.set_auto_prompt_enabled(true);
                e.set_auto_prompt_enabled(false);
            })
            .await
            .unwrap();
        assert_eq!(answer.text, "继续回答");
        assert_eq!(result, e.current_snapshot());
    }

    #[tokio::test]
    async fn digest_recent_window_and_manual_evidence() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        mock.reply("早期决策");
        for i in 0..19 {
            e.ingest_turn(turn(i), |_| panic!()).await;
        }
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while e.current_rolling_digest().is_empty() {
                tokio::task::yield_now().await
            }
        })
        .await
        .unwrap();
        mock.reply("[FOCUS]上线 [EVIDENCE]事实出入");
        let mut updates = vec![];
        let snapshot = e.trigger_manual_query("核实", |s| updates.push(s)).await;
        assert!(updates.first().unwrap().is_streaming);
        assert!(!snapshot.is_streaming);
        assert_eq!(snapshot.evidence.unwrap().citations, ["pin"]);
        let req = mock.requests.lock();
        let prompt = req[1]["messages"][1]["content"].as_str().unwrap();
        assert!(
            prompt.contains("早期决策")
                && prompt.contains("发言7。")
                && !prompt.contains("发言6。")
                && prompt.contains("历史依据")
        );
        assert_eq!(req[1]["model"], "fast");
    }
    #[tokio::test]
    async fn live_tools_publish_progress_then_stream_with_merged_citations() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        for calls in [
            vec![
                call("grep", json!({"pattern":"graceSeconds"})),
                call("search_meetings", json!({"query":"上线"})),
            ],
            vec![call("read", json!({"path":"src/lib.rs"}))],
        ] {
            mock.turns.lock().push_back(LlmAssistantTurn {
                tool_calls: calls,
                finish_reason: Some("tool_calls".into()),
                ..Default::default()
            });
        }
        mock.reply("[FOCUS]超时 [SUBTEXT]上线 [EVIDENCE]已核实 [REPLY_A]确认|可以 [REPLY_B]保留|再看 [CUE]现在");
        let mut updates = vec![];
        let result = e
            .trigger_manual_query("超时多久", |s| updates.push(s))
            .await;
        let statuses: Vec<_> = updates
            .iter()
            .map(|s| s.active_search_status.as_str())
            .filter(|s| !s.is_empty())
            .collect();
        assert_eq!(
            statuses,
            [
                "正在查询本地资料…",
                "正在查代码 · grep graceSeconds",
                "正在查会议 上线",
                "正在查代码 · read src/lib.rs"
            ]
        );
        assert!(updates.iter().any(|s| s.is_streaming
            && s.focus == "超时"
            && s.replies.is_empty()
            && s.active_search_status.is_empty()));
        assert_eq!(
            result.evidence.unwrap().citations,
            ["pin", "src/lib.rs:1", "src:1"]
        );
        assert_eq!(result.replies.len(), 2);
        assert!(!result.is_streaming && result.active_search_status.is_empty());
        let requests = mock.requests.lock();
        assert_eq!(requests.len(), 3);
        assert_eq!(requests[0]["tools"].as_array().unwrap().len(), 3);
        assert_eq!(
            requests[1]["messages"][3]["tool_call_id"],
            requests[1]["messages"][2]["tool_calls"][0]["id"]
        );
        assert!(requests[1]["messages"][3]["content"]
            .as_str()
            .unwrap()
            .contains("example"));
        assert!(requests[2].get("tools").is_none());
    }

    #[tokio::test]
    async fn live_assist_rejects_writes_and_truncated_calls() {
        let mock = Arc::new(Mock::default());
        let local = Arc::new(Local::default());
        let e = MeetingCopilotEngine::new(local.clone(), Some(local.clone()), mock.clone());
        e.configure(
            None,
            String::new(),
            PeerLanguageMode::Chinese,
            settings(),
            None,
            vec![],
        );
        for (reason, tool) in [
            (
                "tool_calls",
                call("manage_todos", json!({"action":"add","task":"禁止写入"})),
            ),
            ("length", call("read", json!({"path":"src/lib.rs"}))),
            ("tool_calls", call("read", json!({"path":"src/lib.rs"}))),
        ] {
            mock.turns.lock().push_back(LlmAssistantTurn {
                tool_calls: vec![tool],
                finish_reason: Some(reason.into()),
                ..Default::default()
            });
        }
        let mut statuses = vec![];
        let result = e
            .trigger_manual_query("查一下", |s| {
                if !s.active_search_status.is_empty() {
                    statuses.push(s.active_search_status);
                }
            })
            .await;
        assert_eq!(statuses, ["正在查询本地资料…"]);
        assert!(result.interjection_cue.contains("失败"));
        assert!(local.todos.lock().is_empty() && local.reads.lock().is_empty());
        assert_eq!(mock.requests.lock().len(), 3);
    }

    #[tokio::test]
    async fn initial_history_search_is_scoped_to_the_live_lookup() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        mock.reply("[FOCUS]培训时长");
        let mut updates = vec![];
        let question = CopilotTurn {
            role: CopilotTurnRole::Peer,
            text: "那店长培训要多久？".into(),
            mentions_me: true,
            ..turn(1)
        };
        e.ingest_turn(question, |s| {
            assert_eq!(s, e.current_snapshot());
            updates.push((s, mock.requests.lock().len()));
        })
        .await;
        assert_eq!(updates[0].0.active_search_status, "正在查询本地资料…");
        assert!(updates[0].0.is_streaming && updates[1].0.is_streaming);
        assert_eq!((updates[0].1, updates[1].1), (0, 0));
        assert!(updates[1..]
            .iter()
            .all(|(s, _)| s.active_search_status.is_empty()));
        assert_eq!(e.current_snapshot().focus, "培训时长");

        let no_history = MeetingCopilotEngine::new(Arc::new(Local::default()), None, mock.clone());
        no_history.configure(
            None,
            String::new(),
            PeerLanguageMode::Chinese,
            settings(),
            None,
            vec![],
        );
        mock.reply("[FOCUS]直接回复");
        let result = no_history
            .trigger_manual_query("继续", |s| assert!(s.active_search_status.is_empty()))
            .await;
        assert_eq!(result.focus, "直接回复");
    }

    #[tokio::test]
    async fn reset_during_history_search_drops_the_pending_status_update() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        let mut count = 0;
        let result = e
            .trigger_manual_query("上次的安排", |s| {
                assert_eq!(s.active_search_status, "正在查询本地资料…");
                count += 1;
                e.reset_session();
            })
            .await;
        assert_eq!(count, 1);
        assert_eq!(result, CopilotInsightSnapshot::default());
        assert_eq!(e.current_snapshot(), result);
        assert!(mock.requests.lock().is_empty());
    }

    #[tokio::test]
    async fn mention_duplicate_and_reset() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        e.update_meeting_context(None, vec![], vec!["小李".into()]);
        mock.reply("[FOCUS]进度");
        let t = CopilotTurn {
            role: CopilotTurnRole::Peer,
            text: "小李，进度".into(),
            ..turn(0)
        };
        let snapshot = e.ingest_turn(t.clone(), |_| {}).await;
        assert_eq!(snapshot.last_trigger_reason, "mentionedMe");
        e.ingest_turn(t, |_| panic!()).await;
        assert_eq!(mock.requests.lock().len(), 1);
        e.reset_session();
        assert_eq!(e.current_snapshot(), CopilotInsightSnapshot::default());
    }
    #[tokio::test]
    async fn cancel_chat_drops_pending_stream_and_allows_retry() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        let other = e.clone();
        let run = tokio::spawn(async move { other.send_chat_message("问题", |_| {}).await });
        mock.started.notified().await;
        e.cancel_chat();
        assert!(matches!(run.await.unwrap(), Err(EarpieceError::Cancelled)));
        assert!(!e.chat_messages().last().unwrap().is_streaming);
        mock.reply("新回答");
        assert_eq!(
            e.send_chat_message("继续", |_| {}).await.unwrap().text,
            "新回答"
        );
        e.clear_chat();
        assert!(e.chat_messages().is_empty());
    }

    #[tokio::test]
    async fn superseded_or_reset_assist_cannot_publish_old_results() {
        let mock = Arc::new(Mock::default());
        let e = engine(mock.clone());
        let start = || {
            let other = e.clone();
            tokio::spawn(async move { other.trigger_manual_query("old", |_| {}).await })
        };
        let first = start();
        mock.started.notified().await;
        mock.reply("[FOCUS]新问题");
        let result = e.trigger_manual_query("new", |_| {}).await;
        first.await.unwrap();
        assert_eq!(result.focus, "新问题");
        assert_eq!(e.current_snapshot(), result);
        mock.started.notified().await;
        let last = start();
        mock.started.notified().await;
        e.reset_session();
        assert_eq!(last.await.unwrap(), CopilotInsightSnapshot::default());
    }
    #[tokio::test]
    async fn cancel_from_step_callback_prevents_write() {
        let mock = Arc::new(Mock::default());
        let db = Arc::new(Local::default());
        let e = MeetingCopilotEngine::new(db.clone(), Some(db.clone()), mock.clone());
        e.configure(
            None,
            String::new(),
            PeerLanguageMode::Chinese,
            settings(),
            None,
            vec![],
        );
        mock.turns.lock().push_back(LlmAssistantTurn {
            tool_calls: vec![call("manage_todos", json!({"action":"add","task":"取消"}))],
            finish_reason: Some("tool_calls".into()),
            ..Default::default()
        });
        mock.reply("写入");
        let result = e
            .send_chat_message("添加", |msgs| {
                if !msgs.last().unwrap().tool_steps.is_empty() {
                    e.cancel_chat()
                }
            })
            .await;
        assert!(matches!(result, Err(EarpieceError::Cancelled)));
        assert!(db.todos.lock().is_empty());
    }
}
