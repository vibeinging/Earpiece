use earpiece_types::*;
use std::collections::{HashMap, HashSet};
pub struct ConversationGrouper;
fn auto_self(s: &SegmentRecord) -> bool {
    s.speaker_id.as_deref() == Some("spk_self")
        && s.speaker_label.as_deref() == Some("我")
        && s.speaker_source.as_deref() == Some("auto")
        && s.speaker_score.is_none()
}
fn peer(s: &SegmentRecord) -> bool {
    s.speaker_label.as_deref() == Some("对方")
}
impl ConversationGrouper {
    pub fn group(
        segments: &[SegmentRecord],
        summaries: &[ConversationSummaryRecord],
        notes: &[NoteRecord],
        chunks: &[ChunkRecord],
    ) -> Vec<Conversation> {
        let mut sorted = segments.to_vec();
        sorted.sort_by_key(|s| (s.start_ms, s.id));
        let origins: HashMap<_, _> = chunks.iter().map(|c| (c.id, &c.origin)).collect();
        let mut calls: HashSet<_> = chunks
            .iter()
            .filter(|c| {
                let d = &c.device_name;
                d.contains("系统")
                    || d.contains("TRTC Audio Device")
                    || d.rsplit_once(" · ").is_some_and(|(_, label)| {
                        [
                            "腾讯会议",
                            "飞书会议",
                            "微信通话",
                            "企业微信",
                            "FaceTime",
                            "Zoom",
                            "Teams",
                            "钉钉",
                            "QQ 通话",
                            "Slack",
                            "Discord",
                            "通话/会议",
                            "线上讲座",
                        ]
                        .iter()
                        .any(|m| label.contains(m))
                    })
            })
            .map(|c| c.id)
            .collect();
        let mut counts = HashMap::<i64, usize>::new();
        let mut scored = HashSet::new();
        for s in &sorted {
            if peer(s) {
                calls.insert(s.chunk_id);
            }
            if s.speaker_score.is_some() {
                scored.insert(s.chunk_id);
            }
            if auto_self(s) {
                *counts.entry(s.chunk_id).or_default() += 1;
            }
        }
        calls.extend(
            counts
                .into_iter()
                .filter_map(|(id, n)| (n >= 2 && !scored.contains(&id)).then_some(id)),
        );
        // A second recorder may contribute sentences during a continuous call.
        let mut spans: Vec<(i64, i64)> = vec![];
        for s in sorted.iter().filter(|s| calls.contains(&s.chunk_id)) {
            if let Some(last) = spans
                .last_mut()
                .filter(|p| s.start_ms.saturating_sub(p.1) <= 300_000)
            {
                last.1 = last.1.max(s.end_ms);
            } else {
                spans.push((s.start_ms, s.end_ms.max(s.start_ms)));
            }
        }
        let mut result: Vec<Conversation> = vec![];
        let mut prev_call = false;
        for s in sorted {
            let mid = s.start_ms.midpoint(s.end_ms);
            let call = calls.contains(&s.chunk_id)
                || spans
                    .get(spans.partition_point(|p| p.1 < mid))
                    .is_some_and(|p| p.0 <= mid);
            let join = result.last_mut().filter(|g| {
                let prev = g.segments.last().unwrap();
                let sources = (origins.get(&prev.chunk_id), origins.get(&s.chunk_id));
                let switched = !call && matches!(sources,(Some(a),Some(b)) if a!=b);
                let gap = if switched { 120_000 } else { 300_000 };
                prev.day == s.day && call == prev_call && s.start_ms.saturating_sub(g.end_ms) < gap
            });
            if let Some(g) = join {
                g.end_ms = g.end_ms.max(s.end_ms);
                g.segments.push(s);
            } else {
                result.push(Conversation {
                    start_ms: s.start_ms,
                    end_ms: s.end_ms,
                    segments: vec![s],
                    is_dual_track_call: false,
                    is_noise_snippet: false,
                });
            }
            prev_call = call;
        }
        for g in &mut result {
            let seg = &g.segments;
            g.is_dual_track_call = seg.iter().any(peer)
                || (!seg.iter().any(|s| s.speaker_score.is_some())
                    && seg.iter().filter(|s| auto_self(s)).count() >= 2);
            let local = seg.iter().any(|s| calls.contains(&s.chunk_id));
            let day = &seg[0].day;
            g.is_noise_snippet = !g.is_dual_track_call
                && !summaries
                    .iter()
                    .any(|s| &s.day == day && s.conversation_start_ms == g.start_ms)
                && !notes.iter().any(|n| {
                    &n.day == day
                        && n.conversation_start_ms
                            .map_or((g.start_ms..=g.end_ms).contains(&n.created_ms), |t| {
                                t == g.start_ms
                            })
                })
                && seg.len() <= if local { 2 } else { 3 }
                && seg
                    .iter()
                    .map(|s| s.display_text().trim().chars().count())
                    .sum::<usize>()
                    < if local { 10 } else { 25 };
        }
        result
    }
}
