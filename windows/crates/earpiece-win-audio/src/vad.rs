const FRAME: usize = 320;
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SpeechSpan {
    pub start_sample: usize,
    pub end_sample: usize,
    /// Excludes pauses even when adjacent spans were joined.
    pub speech_samples: usize,
}
#[derive(Debug, Clone)]
pub struct VoiceActivityDetector {
    floor: f32,
}
impl Default for VoiceActivityDetector {
    fn default() -> Self {
        Self { floor: 0.002 }
    }
}
impl VoiceActivityDetector {
    pub fn new() -> Self {
        Self::default()
    }
    pub(crate) fn voiced(&mut self, x: &[f32]) -> bool {
        let rms = (x.iter().map(|v| v * v).sum::<f32>() / x.len().max(1) as f32).sqrt();
        if !rms.is_finite() {
            return false;
        }
        let speech = rms > (self.floor * 2.8).max(0.006);
        if !speech {
            self.floor += (rms - self.floor) * 0.08;
        }
        speech
    }
    pub fn detect(&self, x: &[f32]) -> Vec<SpeechSpan> {
        let mut detector = self.clone();
        let flags: Vec<_> = x.chunks(FRAME).map(|f| detector.voiced(f)).collect();
        let mut spans = Vec::new();
        let mut cursor = 0;
        while let Some(offset) = flags[cursor..].iter().position(|v| *v) {
            let start = cursor + offset;
            let limit = (start + 1200).min(flags.len());
            let mut end = start + 1;
            let mut pause = None;
            for (i, &active) in flags.iter().enumerate().skip(start + 1) {
                if i - end >= 16 {
                    break;
                }
                if !active {
                    continue;
                }
                if i >= limit {
                    if let Some(split) = pause {
                        end = split
                    }
                    break;
                }
                if i > end && end >= start + 600 {
                    pause = Some(end)
                }
                end = i + 1;
            }
            let end_sample = (end * FRAME).min(x.len());
            let silence = flags[start..end].iter().filter(|v| !**v).count() * FRAME;
            spans.push(SpeechSpan {
                start_sample: start * FRAME,
                end_sample,
                speech_samples: end_sample - start * FRAME - silence,
            });
            cursor = end;
        }
        spans
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn gaps_and_counts() {
        for (gap, n) in [(15, 1), (16, 2)] {
            let mut x = vec![0.2; FRAME * 100];
            x[FRAME * 10..FRAME * (10 + gap)].fill(0.);
            let spans = VoiceActivityDetector::new().detect(&x);
            assert_eq!(spans.len(), n);
            assert_eq!(
                spans.iter().map(|s| s.speech_samples).sum::<usize>(),
                (100 - gap) * FRAME
            );
        }
    }
    #[test]
    fn splits_at_pause() {
        let mut x = vec![0.1; 16000 * 26];
        x[320000..321600].fill(0.);
        let spans = VoiceActivityDetector::new().detect(&x);
        assert_eq!(spans[0].end_sample, 320000);
        assert_eq!(spans[1].start_sample, 321600);
    }
}
