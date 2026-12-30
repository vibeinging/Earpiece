use earpiece_types::{now_ms, CopilotEvidenceCard, CopilotInsightSnapshot, CopilotReplyOption};

const TAGS: [&str; 6] = [
    "[FOCUS]",
    "[SUBTEXT]",
    "[EVIDENCE]",
    "[REPLY_A]",
    "[REPLY_B]",
    "[CUE]",
];

#[derive(Default)]
pub struct CopilotStreamParser {
    pending: String,
    body: String,
    field: Option<usize>,
    snapshot: CopilotInsightSnapshot,
    evidence: Option<CopilotEvidenceCard>,
    replies: [Option<CopilotReplyOption>; 2],
}
impl CopilotStreamParser {
    pub fn new(base_evidence_query: String, base_citations: Vec<String>) -> Self {
        Self {
            evidence: Some(CopilotEvidenceCard {
                id: uuid::Uuid::new_v4().to_string(),
                query: base_evidence_query,
                conclusion: String::new(),
                citations: base_citations,
                is_fact_mismatch_warning: false,
                updated_ms: now_ms(),
            }),
            ..Self::default()
        }
    }
    pub fn ingest(&mut self, delta: &str) -> CopilotInsightSnapshot {
        self.snapshot.is_streaming = true;
        self.snapshot.last_updated_ms = now_ms();
        for c in delta.chars() {
            if c == '[' {
                self.flush_pending();
            }
            if c != '[' && self.pending.is_empty() {
                self.body.push(c);
                continue;
            }
            self.pending.push(c);
            if let Some(i) = TAGS.iter().position(|t| *t == self.pending) {
                self.update();
                self.field = Some(i);
                self.body.clear();
                self.pending.clear();
            } else if !TAGS.iter().any(|t| t.starts_with(&self.pending)) {
                self.flush_pending()
            }
        }
        self.update();
        self.snapshot.clone()
    }
    fn flush_pending(&mut self) {
        self.body.push_str(&self.pending);
        self.pending.clear();
    }
    pub fn finish(&mut self, reason: &str) -> CopilotInsightSnapshot {
        self.snapshot.is_streaming = false;
        self.snapshot.last_trigger_reason = reason.into();
        self.snapshot.last_updated_ms = now_ms();
        self.flush_pending();
        self.update();
        if self.field.is_none() {
            self.snapshot.focus = self.body.trim().into()
        }
        self.snapshot.clone()
    }
    fn update(&mut self) {
        let v = self.body.trim();
        if v.is_empty() {
            return;
        }
        let s = &mut self.snapshot;
        match self.field {
            Some(0) => s.focus = v.into(),
            Some(1) => s.subtext = v.into(),
            Some(2) => {
                let card = self.evidence.get_or_insert_with(|| CopilotEvidenceCard {
                    id: uuid::Uuid::new_v4().to_string(),
                    query: String::new(),
                    conclusion: String::new(),
                    citations: vec![],
                    is_fact_mismatch_warning: false,
                    updated_ms: 0,
                });
                card.conclusion = v.into();
                card.updated_ms = s.last_updated_ms;
                card.is_fact_mismatch_warning = v.contains('⚠') || v.contains("事实出入");
                s.evidence = Some(card.clone());
            }
            Some(i @ 3..=4) => {
                let (reply, hint) = v.split_once("||").unwrap_or((v, ""));
                let (stance, text) = reply
                    .split_once('|')
                    .unwrap_or((if i == 3 { "A" } else { "B" }, reply));
                self.replies[i - 3] = (!text.trim().is_empty()).then(|| CopilotReplyOption {
                    stance: stance.trim().into(),
                    primary_text: text.trim().into(),
                    chinese_hint: (!hint.trim().is_empty()).then(|| hint.trim().into()),
                });
                s.replies = self.replies.iter().flatten().cloned().collect();
            }
            Some(5) => s.interjection_cue = v.into(),
            _ => {}
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn split_tags_and_bilingual() {
        let mut p = CopilotStreamParser::new("q".into(), vec!["src".into()]);
        for c in "[FOCUS]接口[1][SUBTEXT]交付[EVIDENCE]⚠️不一致[REPLY_B]否[REPLY_A]确认 | Yes || 是[CUE]现在[FO".chars(){p.ingest(&c.to_string());}
        let s = p.finish("manualQuery");
        assert_eq!(s.focus, "接口[1]");
        assert_eq!(s.subtext, "交付");
        assert!(s.evidence.unwrap().is_fact_mismatch_warning);
        assert_eq!(s.replies[0].chinese_hint.as_deref(), Some("是"));
        assert_eq!(s.replies[1].stance, "B");
        assert_eq!(s.interjection_cue, "现在[FO");
        assert!(!s.is_streaming);
    }
}
