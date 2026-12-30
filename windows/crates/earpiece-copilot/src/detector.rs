use earpiece_types::{CopilotTurn, CopilotTurnRole};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CopilotTriggerKind {
    MentionedMe,
    None,
    PeerQuestion,
    TechnicalOrHistoryClaim,
    LongMonologueInterjection,
    ManualQuery(String),
}

pub fn detect_mentions_me(text: &str, aliases: &[String]) -> bool {
    let text = text.to_lowercase();
    aliases.iter().any(|a| {
        let alias = a.trim().to_lowercase();
        if alias.is_empty() {
            return false;
        }
        let word = |c: char| c.is_ascii_alphanumeric() || c == '_';
        text.match_indices(&alias).any(|(i, _)| {
            !(alias.starts_with(word) && text[..i].ends_with(word)
                || alias.ends_with(word) && text[i + alias.len()..].starts_with(word))
        })
    })
}

pub struct QuestionAndClaimDetector;
impl QuestionAndClaimDetector {
    pub fn evaluate(
        latest: &CopilotTurn,
        recent: &[CopilotTurn],
        now_ms: i64,
        workspace_hit_score: f64,
    ) -> CopilotTriggerKind {
        use CopilotTriggerKind::*;
        let text = latest.text.trim().to_lowercase();
        if !latest.is_final || latest.role == CopilotTurnRole::Me || text.is_empty() {
            return None;
        }
        if latest.mentions_me {
            return MentionedMe;
        }
        let contains = |words: &[&str]| words.iter().any(|w| text.contains(w));
        if contains(&[
            "?",
            "？",
            "吗",
            "怎么",
            "如何",
            "为什么",
            "能否",
            "是否",
            "是不是",
            "什么",
            "多少",
            "哪儿",
            "哪里",
            "哪个",
            "能不能",
            "请问",
            "你觉得",
            "你看呢",
        ]) || [
            "how ", "what ", "when ", "why ", "which ", "who ", "where ", "can ", "could ",
            "would ", "should ", "do you ", "does ", "are we ", "is it ",
        ]
        .iter()
        .any(|w| text.starts_with(w))
        {
            return PeerQuestion;
        }
        if workspace_hit_score >= 3.
            || contains(&[
                "上次",
                "之前",
                "当时",
                "约定",
                "承诺",
                "已经",
                "支持",
                "实现了",
                "接口",
                "数据库",
                "代码",
                "版本",
                "性能",
                "延迟",
                "上线",
                "last time",
                "previously",
                "agreed",
                "already",
                "supports",
                "implemented",
                "latency",
                "api ",
                "database",
            ])
        {
            return TechnicalOrHistoryClaim;
        }
        let mut start = latest.start_ms;
        let mut count = 1;
        for turn in recent.iter().rev().filter(|t| t.id != latest.id) {
            if turn.role != latest.role
                || !turn.is_final
                || turn.start_ms > start
                || start.abs_diff(turn.start_ms) > 30_000
            {
                break;
            }
            start = turn.start_ms;
            count += 1;
        }
        if text.chars().count() >= 240 || (count >= 3 && now_ms.saturating_sub(start) >= 45_000) {
            LongMonologueInterjection
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn alias_boundaries() {
        let names = ["".into(), "Ann".into(), "小李".into()];
        assert!(detect_mentions_me("ANN，你好", &names));
        assert!(detect_mentions_me("请小李回答", &names));
        assert!(!detect_mentions_me("Joanna", &names));
    }
    #[test]
    fn priority_and_continuity() {
        use CopilotTriggerKind::*;
        let turns = [0, 25000, 45000].map(|start_ms| CopilotTurn {
            id: start_ms.to_string(),
            start_ms,
            role: CopilotTurnRole::Peer,
            text: "继续".into(),
            translated_text: Option::None,
            is_final: true,
            speaker_name: Option::None,
            mentions_me: false,
        });
        let mut t = turns[2].clone();
        let detect = |t: &CopilotTurn| QuestionAndClaimDetector::evaluate(t, &turns, 45000, 0.);
        assert_eq!(detect(&t), LongMonologueInterjection);
        t.text = "已经上线".into();
        assert_eq!(detect(&t), TechnicalOrHistoryClaim);
        t.text = "How about API latency".into();
        assert_eq!(detect(&t), PeerQuestion);
        t.mentions_me = true;
        assert_eq!(detect(&t), MentionedMe);
        t.role = CopilotTurnRole::Me;
        assert_eq!(detect(&t), None);
    }
}
