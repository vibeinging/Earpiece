use crate::{resample_to_16k_mono, SAMPLE_RATE};
use anyhow::{ensure, Result};
use hound::{SampleFormat, WavReader, WavSpec, WavWriter};
use std::{
    fs::{self, File},
    io::BufWriter,
    path::{Path, PathBuf},
};
#[derive(Debug, Clone)]
pub struct SealedChunk {
    pub path: PathBuf,
    pub frames: u64,
    pub channels: u16,
    pub duration_ms: u64,
    pub digital_silence: bool,
}
impl SealedChunk {
    /// No ASR/VAD result can prove silence. Require zero samples on every
    /// recorded track before quantization and no evidence of missing audio.
    pub fn remove_if_silent(&self, enabled: bool, dropped: i64, failed: bool, empty: bool) -> bool {
        if enabled && self.digital_silence && dropped == 0 && !failed && empty {
            match fs::remove_file(&self.path) {
                Ok(()) => return true,
                Err(error) => tracing::warn!("清理静音录音失败，保留原声: {error}"),
            }
        }
        false
    }
}
struct Pending {
    writer: WavWriter<BufWriter<File>>,
    path: PathBuf,
    frames: u64,
    digital_silence: bool,
}
pub struct ChunkWriter {
    dir: PathBuf,
    channels: u16,
    limit: u64,
    current: Option<Pending>,
}
impl ChunkWriter {
    pub fn new(dir: &Path, stereo: bool) -> Result<Self> {
        Self::with_duration(dir, stereo, 300)
    }
    pub fn with_duration(dir: &Path, stereo: bool, seconds: u32) -> Result<Self> {
        let limit = seconds as u64 * SAMPLE_RATE as u64;
        let channels = if stereo { 2 } else { 1 };
        ensure!(
            limit > 0 && limit * channels as u64 * 2 + 44 <= u32::MAX as u64,
            "WAV 分块时长无效"
        );
        fs::create_dir_all(dir)?;
        Ok(Self {
            dir: dir.into(),
            channels,
            limit,
            current: None,
        })
    }
    /// Pass an empty slice for a disabled track. Mono uses the first enabled track.
    pub fn write(&mut self, mic: &[f32], system: &[f32]) -> Result<Vec<SealedChunk>> {
        ensure!(
            mic.is_empty() || system.is_empty() || mic.len() == system.len(),
            "左右声道帧数不一致"
        );
        let mut sealed = Vec::new();
        for i in 0..mic.len().max(system.len()) {
            if self.current.is_none() {
                let path = self.dir.join(format!("{}.part", uuid::Uuid::new_v4()));
                let writer = WavWriter::new(
                    BufWriter::new(File::create_new(&path)?),
                    WavSpec {
                        channels: self.channels,
                        sample_rate: SAMPLE_RATE,
                        bits_per_sample: 16,
                        sample_format: SampleFormat::Int,
                    },
                )?;
                self.current = Some(Pending {
                    writer,
                    path,
                    frames: 0,
                    digital_silence: true,
                });
            }
            let p = self.current.as_mut().unwrap();
            let right = system.get(i).copied().unwrap_or_default();
            let left = mic
                .get(i)
                .copied()
                .unwrap_or(if self.channels == 1 { right } else { 0. });
            for sample in [left, right].iter().take(self.channels as usize) {
                p.digital_silence &= *sample == 0.;
                p.writer.write_sample((sample * 32768.).round() as i16)?;
            }
            p.frames += 1;
            if p.frames == self.limit {
                sealed.extend(self.finish()?)
            }
        }
        Ok(sealed)
    }
    pub fn finish(&mut self) -> Result<Option<SealedChunk>> {
        let Some(p) = self.current.take() else {
            return Ok(None);
        };
        p.writer.finalize()?;
        let path = p.path.with_extension("wav");
        fs::rename(p.path, &path)?;
        Ok(Some(SealedChunk {
            path,
            frames: p.frames,
            digital_silence: p.digital_silence,
            channels: self.channels,
            duration_ms: p.frames * 1000 / SAMPLE_RATE as u64,
        }))
    }
}
impl Drop for ChunkWriter {
    fn drop(&mut self) {
        if let Err(e) = self.finish() {
            tracing::error!("WAV 封口失败 {e}")
        }
    }
}
/// Read the recorder's 16 kHz WAV in one-minute windows so a long retry
/// cannot consume memory proportional to the entire recording.
pub fn visit_recording(
    path: &Path,
    mut visit: impl FnMut(i64, usize, &[f32]) -> Result<()>,
) -> Result<()> {
    let mut reader = WavReader::open(path)?;
    let spec = reader.spec();
    ensure!(
        (1..=2).contains(&spec.channels)
            && spec.sample_rate == SAMPLE_RATE
            && spec.sample_format == SampleFormat::Int
            && spec.bits_per_sample == 16,
        "不支持的录音格式"
    );
    let mut samples = reader.samples::<i16>();
    let mut offset = 0;
    let mut tracks = [Vec::new(), Vec::new()];
    loop {
        for (i, s) in samples
            .by_ref()
            .take(60 * SAMPLE_RATE as usize * spec.channels as usize)
            .enumerate()
        {
            tracks[i % spec.channels as usize].push(s? as f32 / 32768.);
        }
        if tracks[0].is_empty() {
            break;
        }
        let frames = tracks[0].len();
        for (i, track) in tracks.iter_mut().enumerate().take(spec.channels as usize) {
            visit(offset, i, track)?;
            track.clear();
        }
        offset += (frames / 16) as i64;
    }
    Ok(())
}
/// Mono has an empty right channel.
pub fn read_wav_channels_16k(path: &Path) -> Result<(Vec<f32>, Vec<f32>)> {
    let mut reader = WavReader::open(path)?;
    let spec = reader.spec();
    ensure!(
        (1..=2).contains(&spec.channels) && spec.sample_rate > 0,
        "不支持的 WAV 格式"
    );
    let mut channels = [Vec::new(), Vec::new()];
    match spec.sample_format {
        SampleFormat::Float => {
            for (i, s) in reader.samples::<f32>().enumerate() {
                channels[i % spec.channels as usize].push(s?)
            }
        }
        SampleFormat::Int => {
            let scale = 2f32.powi(spec.bits_per_sample as i32 - 1);
            for (i, s) in reader.samples::<i32>().enumerate() {
                channels[i % spec.channels as usize].push(s? as f32 / scale)
            }
        }
    }
    let [l, r] = channels.map(|v| {
        if spec.sample_rate == SAMPLE_RATE {
            v
        } else {
            resample_to_16k_mono(&v, spec.sample_rate, 1)
        }
    });
    Ok((l, r))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rotates_and_seals() -> Result<()> {
        let d = tempfile::tempdir()?;
        let mut w = ChunkWriter::with_duration(d.path(), true, 1)?;
        assert!(w.write(&[0.5], &[-0.5])?.is_empty());
        assert_eq!(
            fs::read_dir(d.path())?
                .next()
                .unwrap()?
                .path()
                .extension()
                .unwrap(),
            "part"
        );
        let out = w.write(&vec![0.5; 32000], &vec![-0.5; 32000])?;
        assert_eq!(out.len(), 2);
        let (l, r) = read_wav_channels_16k(&out[0].path)?;
        assert_eq!(l, vec![0.5; 16000]);
        assert_eq!(r, vec![-0.5; 16000]);
        assert_eq!(w.finish()?.unwrap().frames, 1);
        assert!(w.finish()?.is_none());
        Ok(())
    }
    #[test]
    fn keep_quiet_or_uncertain_chunks() -> Result<()> {
        let d = tempfile::tempdir()?;
        let mut writer = ChunkWriter::new(d.path(), true)?;
        for (left, right) in [(1e-9, 0.), (0., 0.1), (f32::NAN, 0.)] {
            writer.write(&[left], &[right])?;
            let chunk = writer.finish()?.unwrap();
            assert!(!chunk.remove_if_silent(true, 0, false, true));
            assert!(chunk.path.exists());
        }
        writer.write(&[0.], &[0.])?;
        let chunk = writer.finish()?.unwrap();
        assert!(!chunk.remove_if_silent(false, 0, false, true));
        assert!(!chunk.remove_if_silent(true, 1, false, true));
        assert!(!chunk.remove_if_silent(true, 0, true, true));
        assert!(!chunk.remove_if_silent(true, 0, false, false));
        assert!(chunk.path.exists());
        assert!(chunk.remove_if_silent(true, 0, false, true));
        assert!(!chunk.path.exists());
        Ok(())
    }
    #[test]
    fn mono() -> Result<()> {
        let d = tempfile::tempdir()?;
        let mut w = ChunkWriter::new(d.path(), false)?;
        w.write(&[], &[0.25])?;
        assert_eq!(
            read_wav_channels_16k(&w.finish()?.unwrap().path)?,
            (vec![0.25], vec![])
        );
        Ok(())
    }
}
