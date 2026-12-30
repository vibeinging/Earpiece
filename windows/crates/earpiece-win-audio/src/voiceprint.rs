use crate::{
    asr::{Asset, Model},
    day_key_from_ms, CopilotTurnRole, LocalModelStatus, SegmentRecord, SpeakerRecord,
    TranscribedUtterance, VoiceActivityDetector, SAMPLE_RATE,
};
use anyhow::{ensure, Result};
use std::path::Path;
const CAMP: &[Asset] = &[
    Asset {
        name: "campplus.onnx",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx",
        hash: "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25",
    },
];
fn norm(v: &[f32]) -> f64 {
    v.iter().map(|&x| (x as f64).powi(2)).sum::<f64>().sqrt()
}
pub fn l2_normalize(v: &[f32]) -> Vec<f32> {
    let n = norm(v);
    if n == 0. || !n.is_finite() {
        return vec![0.; v.len()];
    }
    v.iter().map(|&x| (x as f64 / n) as f32).collect()
}
pub fn cosine_similarity(a: &[f32], b: &[f32]) -> f32 {
    let n = norm(a) * norm(b);
    if n == 0. || !n.is_finite() || a.len() != b.len() {
        return 0.;
    }
    (a.iter()
        .zip(b)
        .map(|(&x, &y)| x as f64 * y as f64)
        .sum::<f64>()
        / n)
        .clamp(-1., 1.) as f32
}
#[derive(Clone, Debug, PartialEq)]
pub struct VoiceprintMatch {
    pub speaker_id: String,
    pub score: f32,
}

/// Without a confident match a microphone can contain *any* speaker.
/// System audio still carries the remote track role without assigning an ID.
pub fn labeled_segment(
    base: i64,
    track: usize,
    utterance: TranscribedUtterance,
    matched: Option<(&SpeakerRecord, f64)>,
) -> (SegmentRecord, CopilotTurnRole) {
    let start_ms = base + utterance.start_ms;
    let (name, role) = match matched {
        Some((speaker, _)) => (
            speaker.name.as_str(),
            if speaker.is_self {
                CopilotTurnRole::Me
            } else {
                CopilotTurnRole::Peer
            },
        ),
        None if track == 1 => ("对方", CopilotTurnRole::Peer),
        None => ("未知说话人", CopilotTurnRole::Mixed),
    };
    (
        SegmentRecord {
            id: 0,
            chunk_id: 0,
            day: day_key_from_ms(start_ms),
            start_ms,
            end_ms: base + utterance.end_ms,
            text: utterance.text,
            speaker_id: matched.map(|(s, _)| s.id.clone()),
            speaker_label: Some(name.to_owned()),
            speaker_source: matched.map(|_| "voiceprint".into()),
            speaker_score: matched.map(|(_, score)| score),
            refined_text: None,
            refined_model: None,
            translated_text: None,
        },
        role,
    )
}

fn identify<'a>(
    query: &[f32],
    enrollments: &[(String, Vec<f32>, i64)],
    speakers: &'a [SpeakerRecord],
) -> Option<(&'a SpeakerRecord, f64)> {
    let best = VoiceprintService::match_speaker(query, enrollments, 0.70)?;
    // Use the same minimum margin between different speakers as on macOS.
    if enrollments
        .iter()
        .any(|(id, v, _)| id != &best.speaker_id && cosine_similarity(query, v) > best.score - 0.08)
    {
        return None;
    }
    let speaker = speakers.iter().find(|s| s.id == best.speaker_id)?;
    Some((speaker, best.score as f64))
}

pub struct VoiceprintService(Model);
impl VoiceprintService {
    pub fn new(model_dir: &Path, runtime_dir: &Path) -> Self {
        Self(Model::new(model_dir, runtime_dir, CAMP))
    }
    pub fn status(&self) -> LocalModelStatus {
        self.0.status()
    }
    pub async fn download(&self, progress: impl FnMut(f64)) -> Result<LocalModelStatus> {
        self.0.download(progress).await
    }
    pub fn delete(&self) -> Result<()> {
        self.0.delete()
    }
    pub fn extract(&self, x: &[f32]) -> Result<Vec<f32>> {
        let v = self.0.embed(x)?;
        ensure!(
            v.len() == 192 && norm(&v) > 0. && norm(&v).is_finite(),
            "无效 CAM++ 声纹"
        );
        Ok(l2_normalize(&v))
    }
    pub fn identify_utterance<'a>(
        &self,
        samples: &[f32],
        enrollments: &[(String, Vec<f32>, i64)],
        speakers: &'a [SpeakerRecord],
    ) -> Option<(&'a SpeakerRecord, f64)> {
        if enrollments.is_empty()
            || VoiceActivityDetector::new()
                .detect(samples)
                .iter()
                .map(|s| s.speech_samples)
                .sum::<usize>()
                < 1200 * 16
        {
            return None;
        }
        match self.extract(samples) {
            Ok(vector) => identify(&vector, enrollments, speakers),
            Err(error) => {
                tracing::warn!("无法识别声纹: {error}");
                None
            }
        }
    }
    pub fn enroll_self(&self, x: &[f32]) -> Result<(Vec<f32>, i64)> {
        let (speech, ms) = Self::enrollment_audio(x)?;
        Ok((self.extract(&speech)?, ms))
    }
    fn enrollment_audio(x: &[f32]) -> Result<(Vec<f32>, i64)> {
        let n = 8 * SAMPLE_RATE as usize;
        ensure!(x.len() >= n, "请录满 8 秒");
        let mut audio = Vec::new();
        let mut count = 0;
        for span in VoiceActivityDetector::new().detect(&x[..n]) {
            audio.extend_from_slice(&x[span.start_sample..span.end_sample]);
            count += span.speech_samples;
        }
        ensure!(count >= 1200 * 16, "有效人声不足 1200 毫秒");
        Ok((audio, (count / 16) as i64))
    }
    pub fn match_speaker(
        query: &[f32],
        enrollments: &[(String, Vec<f32>, i64)],
        threshold: f32,
    ) -> Option<VoiceprintMatch> {
        let valid = |v: &[f32]| v.len() == 192 && norm(v) > 0. && norm(v).is_finite();
        if !valid(query) {
            return None;
        }
        enrollments
            .iter()
            .filter(|(_, v, _)| valid(v))
            .map(|(speaker_id, v, _)| VoiceprintMatch {
                speaker_id: speaker_id.clone(),
                score: cosine_similarity(query, v),
            })
            .filter(|m| m.score >= threshold)
            .max_by(|a, b| a.score.total_cmp(&b.score))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    // Test-only DFT. Synthetic features must never enter the CAM++ enrollment store.
    #[test]
    fn shared_microphone_requires_confident_voiceprint() {
        let mut me = vec![0.; 192];
        me[0] = 1.;
        let mut other = vec![0.; 192];
        other[1] = 1.;
        let mut profiles = vec![("self".into(), me.clone(), 3000)];
        let speakers = [SpeakerRecord {
            id: "self".into(),
            name: "我".into(),
            is_self: true,
            source: "manual".into(),
            updated_ms: 0,
        }];
        let segment = |q: &[f32], profiles: &[(String, Vec<f32>, i64)]| {
            labeled_segment(
                0,
                0,
                TranscribedUtterance {
                    start_ms: 0,
                    end_ms: 1500,
                    text: "发言".into(),
                },
                identify(q, profiles, &speakers),
            )
        };
        let (row, role) = segment(&me, &profiles);
        assert_eq!(role, CopilotTurnRole::Me);
        assert_eq!(row.speaker_id.as_deref(), Some("self"));
        assert_eq!(row.speaker_source.as_deref(), Some("voiceprint"));
        assert_eq!(row.speaker_score, Some(1.));
        let (unknown, role) = segment(&other, &profiles);
        assert_eq!(role, CopilotTurnRole::Mixed);
        assert_eq!(unknown.speaker_id, None);
        assert_eq!(unknown.speaker_label.as_deref(), Some("未知说话人"));
        profiles.push(("other".into(), me.clone(), 3000));
        assert!(segment(&me, &profiles).0.speaker_id.is_none());
    }
    fn spectrum(x: &[f32]) -> Vec<f32> {
        let mut energy = vec![0.; 192];
        for frame in x.as_chunks::<400>().0 {
            for (i, e) in energy.iter_mut().enumerate() {
                let mut real = 0.;
                let mut imag = 0.;
                for (j, &s) in frame.iter().enumerate() {
                    let (sin, cos) =
                        (std::f32::consts::TAU * ((i + 1) * j) as f32 / 400.).sin_cos();
                    real += s * cos;
                    imag += s * sin;
                }
                *e += real * real + imag * imag
            }
        }
        l2_normalize(&energy)
    }
    #[test]
    fn enrollment_boundaries() {
        let mut x = vec![0.; 128000];
        assert!(VoiceprintService::enrollment_audio(&x).is_err());
        x[..19200].fill(0.1);
        assert!(VoiceprintService::enrollment_audio(&x[1..]).is_err());
        assert_eq!(VoiceprintService::enrollment_audio(&x).unwrap().1, 1200);
        x[320..640].fill(0.);
        assert!(VoiceprintService::enrollment_audio(&x).is_err());
    }
    #[test]
    fn matches_frequency() {
        let tone = |hz: f32| {
            spectrum(
                &(0..800)
                    .map(|i| (i as f32 * hz * std::f32::consts::TAU / 16000.).sin())
                    .collect::<Vec<_>>(),
            )
        };
        let me = tone(440.);
        let other = tone(880.);
        assert_eq!(me.len(), 192);
        assert!(cosine_similarity(&me, &other) < 0.01);
        let rows = vec![
            ("peer".into(), other, 8000),
            ("me".into(), me.clone(), 8000),
        ];
        assert_eq!(
            VoiceprintService::match_speaker(&me, &rows, 0.8)
                .unwrap()
                .speaker_id,
            "me"
        );
        assert!(VoiceprintService::match_speaker(&[0.; 192], &rows, 0.).is_none());
        assert_eq!(cosine_similarity(&[f32::NAN], &[1.]), 0.);
    }
}
