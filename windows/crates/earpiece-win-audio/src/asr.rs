use crate::{LocalModelStatus, VoiceActivityDetector, SAMPLE_RATE};
use anyhow::{ensure, Context, Result};
use parking_lot::Mutex;
use sha2::{Digest, Sha256};
use std::{
    ffi::{c_char, c_void, CStr, CString},
    path::{Path, PathBuf},
    sync::{mpsc, Arc},
    time::{Duration, Instant},
};
use tokio::io::AsyncWriteExt;
pub const IDLE_UNLOAD_SECONDS: u64 = 600;
pub(crate) struct Asset {
    pub name: &'static str,
    pub url: &'static str,
    pub hash: &'static str,
}
const SENSE: &[Asset] = &[
    Asset {
        name: "tokens.txt",
        url: "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/tokens.txt",
        hash: "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
    },
    Asset {
        name: "model.int8.onnx",
        url: "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx",
        hash: "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
    },
];

struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}
#[derive(Default)]
struct State {
    runtime: Option<(Runtime, Instant)>,
    status: Option<LocalModelStatus>,
    timer: Option<mpsc::Sender<()>>,
}
fn expire_idle<T>(runtime: &mut Option<(T, Instant)>, now: Instant) -> Duration {
    let timeout = Duration::from_secs(IDLE_UNLOAD_SECONDS);
    if let Some((_, last)) = runtime {
        let remaining = timeout.saturating_sub(now.saturating_duration_since(*last));
        if !remaining.is_zero() {
            return remaining;
        }
        *runtime = None;
    }
    timeout
}

pub(crate) struct Model {
    dir: PathBuf,
    dll: PathBuf,
    assets: &'static [Asset],
    state: Arc<Mutex<State>>,
    operation: tokio::sync::Mutex<()>,
}
impl Model {
    pub fn new(dir: &Path, runtime: &Path, assets: &'static [Asset]) -> Self {
        Self {
            dir: dir.into(),
            dll: runtime.join("sherpa-onnx-c-api.dll"),
            assets,
            state: Default::default(),
            operation: Default::default(),
        }
    }
    pub fn status(&self) -> LocalModelStatus {
        let s = self.state.lock();
        if let Some(status) = &s.status {
            return status.clone();
        }
        let mut bytes = 0;
        for a in self.assets {
            match self.dir.join(a.name).metadata() {
                Ok(m) if m.is_file() && m.len() > 0 => bytes += m.len(),
                _ => return LocalModelStatus::NotDownloaded,
            }
        }
        LocalModelStatus::Ready {
            bytes,
            loaded_in_memory: s.runtime.is_some(),
        }
    }
    pub fn delete(&self) -> Result<()> {
        let _op = self.operation.try_lock().context("正在下载模型")?;
        let mut state = self.state.lock();
        *state = State::default();
        for a in self.assets {
            if let Err(e) = std::fs::remove_file(self.dir.join(a.name)) {
                if e.kind() != std::io::ErrorKind::NotFound {
                    return Err(e.into());
                }
            }
        }
        Ok(())
    }
    pub async fn download(&self, mut on_progress: impl FnMut(f64)) -> Result<LocalModelStatus> {
        let _op = self.operation.lock().await;
        struct Reset<'a>(&'a Mutex<State>);
        impl Drop for Reset<'_> {
            fn drop(&mut self) {
                let mut s = self.0.lock();
                if matches!(s.status, Some(LocalModelStatus::Downloading { .. })) {
                    s.status = None
                }
            }
        }
        let reset = Reset(&self.state);
        let mut progress = |p| {
            self.state.lock().status = Some(LocalModelStatus::Downloading { progress: p });
            on_progress(p)
        };
        progress(0.);
        let result: Result<()> = async {
            tokio::fs::create_dir_all(&self.dir).await?;
            let client = reqwest::Client::builder()
                .https_only(true)
                .connect_timeout(Duration::from_secs(20))
                .read_timeout(Duration::from_secs(60))
                .build()?;
            for (i, a) in self.assets.iter().enumerate() {
                let mut response = client.get(a.url).send().await?.error_for_status()?;
                let tmp = Temp(self.dir.join(format!("{}.part", uuid::Uuid::new_v4())));
                let mut file = tokio::fs::File::create_new(&tmp.0).await?;
                let mut hash = Sha256::new();
                let total = response.content_length().filter(|n| *n > 0);
                let mut bytes = 0;
                while let Some(chunk) = response.chunk().await? {
                    bytes += chunk.len() as u64;
                    ensure!(bytes <= 512 * 1024 * 1024, "模型文件过大");
                    file.write_all(&chunk).await?;
                    hash.update(&chunk);
                    if let Some(n) = total {
                        progress(
                            (i as f64 + (bytes as f64 / n as f64).min(0.99))
                                / self.assets.len() as f64,
                        )
                    }
                }
                file.flush().await?;
                file.sync_all().await?;
                drop(file);
                ensure!(
                    format!("{:x}", hash.finalize()) == a.hash,
                    "{} 校验失败",
                    a.name
                );
                tokio::fs::rename(&tmp.0, self.dir.join(a.name)).await?;
            }
            Ok(())
        }
        .await;
        if let Err(e) = result {
            self.state.lock().status = Some(LocalModelStatus::Failed {
                message: e.to_string(),
            });
            return Err(e);
        }
        self.state.lock().runtime = None;
        drop(reset);
        on_progress(1.);
        Ok(self.status())
    }
    fn run<T>(&self, x: &[f32], infer: impl FnOnce(&Runtime, &[f32]) -> Result<T>) -> Result<T> {
        ensure!(
            !x.is_empty() && x.len() <= i32::MAX as usize && x.iter().all(|s| s.is_finite()),
            "无效的音频样本"
        );
        let mut s = self.state.lock();
        ensure!(
            !matches!(s.status, Some(LocalModelStatus::Downloading { .. })),
            "模型下载中"
        );
        if s.runtime.is_none() {
            for a in self.assets {
                ensure!(
                    self.dir.join(a.name).is_file(),
                    "请先下载模型，缺少 {}",
                    a.name
                )
            }
            let runtime = Runtime::load(&self.dll, &self.dir, self.assets)?;
            if s.timer.is_none() {
                let weak = Arc::downgrade(&self.state);
                let (tx, rx) = mpsc::channel();
                std::thread::Builder::new()
                    .name("earpiece-model-idle".into())
                    .spawn(move || {
                        let timeout = Duration::from_secs(IDLE_UNLOAD_SECONDS);
                        let mut wait = timeout;
                        loop {
                            match rx.recv_timeout(wait) {
                                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                                Ok(()) => wait = timeout,
                                Err(mpsc::RecvTimeoutError::Timeout) => {
                                    let Some(state) = weak.upgrade() else { break };
                                    let mut state = state.lock();
                                    wait = expire_idle(&mut state.runtime, Instant::now());
                                }
                            }
                        }
                    })?;
                s.timer = Some(tx)
            }
            s.runtime = Some((runtime, Instant::now()));
        }
        let (runtime, last) = s.runtime.as_mut().context("模型尚未加载")?;
        let result = infer(runtime, x);
        *last = Instant::now();
        if let Some(timer) = &s.timer {
            let _ = timer.send(());
        }
        result
    }
    pub fn embed(&self, x: &[f32]) -> Result<Vec<f32>> {
        self.run(x, Runtime::embed)
    }
}

// C ABI from sherpa-onnx v1.12.14 c-api.h. All unused nested groups are
// zero-initialized. Arrays group adjacent pointer-only fields in header order.
type Str = *const c_char;
type Ptr = *const c_void;
type Destroy = unsafe extern "C" fn(Ptr);
type Accept = unsafe extern "C" fn(Ptr, i32, *const f32, i32);
#[repr(C)]
struct RecognizerConfig {
    sample_rate: i32,
    feature_dim: i32,
    transducer_paraformer_nemo_whisper: [Str; 9],
    whisper_tail: i32,
    tdnn: Str,
    tokens: Str,
    threads: i32,
    debug: i32,
    provider: Str,
    model_type: Str,
    unit: Str,
    bpe: Str,
    telespeech: Str,
    sense_model: Str,
    language: Str,
    itn: i32,
    moon_fire_dolphin_zip_canary: [Str; 12],
    pnc: i32,
    wenet: Str,
    lm: Str,
    scale: f32,
    method: Str,
    max_paths: i32,
    hotwords: Str,
    hotwords_score: f32,
    fsts: Str,
    fars: Str,
    blank_penalty: f32,
    homophone: [Str; 3],
}
#[repr(C)]
struct SpeakerConfig {
    model: Str,
    threads: i32,
    debug: i32,
    provider: Str,
}
struct Handle(Ptr, Destroy);
impl Handle {
    fn new(p: Ptr, free: Destroy) -> Result<Self> {
        ensure!(!p.is_null(), "Sherpa ONNX 返回空指针，请检查模型和运行库");
        Ok(Self(p, free))
    }
}
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe { (self.1)(self.0) }
    }
}
struct Runtime {
    model: Handle,
    lib: libloading::Library,
}
// Model is never used concurrently. The owning mutex also serializes teardown;
// the native handle is destroyed before its backing DLL is unloaded.
unsafe impl Send for Runtime {}
impl Runtime {
    fn load(dll: &Path, dir: &Path, assets: &[Asset]) -> Result<Self> {
        let path = dll
            .canonicalize()
            .context("请安装 sherpa-onnx-c-api.dll 1.12.14 及其依赖")?;
        let name = |file: &str| -> Result<CString> {
            Ok(CString::new(
                dir.join(file).to_str().context("无效模型路径")?,
            )?)
        };
        unsafe {
            #[cfg(windows)]
            let lib: libloading::Library =
                libloading::os::windows::Library::load_with_flags(path, 0x100 | 0x1000)
                    .context("无法加载 sherpa-onnx-c-api.dll 或其依赖")?
                    .into();
            #[cfg(not(windows))]
            let lib = libloading::Library::new(path)?;
            let version = lib.get::<unsafe extern "C" fn() -> Str>(b"SherpaOnnxGetVersionStr")?();
            ensure!(
                !version.is_null()
                    && matches!(CStr::from_ptr(version).to_bytes(), b"1.12.14" | b"v1.12.14"),
                "需要 sherpa-onnx-c-api.dll 1.12.14"
            );
            let model = if assets.len() == 2 {
                let tokens = name("tokens.txt")?;
                let onnx = name("model.int8.onnx")?;
                let mut config: RecognizerConfig = std::mem::zeroed();
                config.sample_rate = SAMPLE_RATE as i32;
                config.feature_dim = 80;
                config.tokens = tokens.as_ptr();
                config.threads = 2;
                config.provider = c"cpu".as_ptr();
                config.sense_model = onnx.as_ptr();
                config.language = c"auto".as_ptr();
                config.itn = 1;
                config.method = c"greedy_search".as_ptr();
                let free = *lib.get::<Destroy>(b"SherpaOnnxDestroyOfflineRecognizer")?;
                Handle::new(
                    lib.get::<unsafe extern "C" fn(*const RecognizerConfig) -> Ptr>(
                        b"SherpaOnnxCreateOfflineRecognizer",
                    )?(&config),
                    free,
                )?
            } else {
                let onnx = name(assets[0].name)?;
                let config = SpeakerConfig {
                    model: onnx.as_ptr(),
                    threads: 2,
                    debug: 0,
                    provider: c"cpu".as_ptr(),
                };
                let free = *lib.get::<Destroy>(b"SherpaOnnxDestroySpeakerEmbeddingExtractor")?;
                let h = Handle::new(
                    lib.get::<unsafe extern "C" fn(*const SpeakerConfig) -> Ptr>(
                        b"SherpaOnnxCreateSpeakerEmbeddingExtractor",
                    )?(&config),
                    free,
                )?;
                ensure!(
                    lib.get::<unsafe extern "C" fn(Ptr) -> i32>(
                        b"SherpaOnnxSpeakerEmbeddingExtractorDim"
                    )?(h.0)
                        == 192,
                    "CAM++ 声纹维度错误"
                );
                h
            };
            Ok(Self { model, lib })
        }
    }
    unsafe fn stream(
        &self,
        x: &[f32],
        create: &[u8],
        accept: &[u8],
        destroy: &[u8],
    ) -> Result<Handle> {
        let free = *self.lib.get::<Destroy>(destroy)?;
        let stream = Handle::new(
            self.lib.get::<unsafe extern "C" fn(Ptr) -> Ptr>(create)?(self.model.0),
            free,
        )?;
        self.lib.get::<Accept>(accept)?(stream.0, SAMPLE_RATE as i32, x.as_ptr(), x.len() as i32);
        Ok(stream)
    }
    fn decode(&self, x: &[f32]) -> Result<String> {
        unsafe {
            let stream = self.stream(
                x,
                b"SherpaOnnxCreateOfflineStream",
                b"SherpaOnnxAcceptWaveformOffline",
                b"SherpaOnnxDestroyOfflineStream",
            )?;
            self.lib
                .get::<unsafe extern "C" fn(Ptr, Ptr)>(b"SherpaOnnxDecodeOfflineStream")?(
                self.model.0,
                stream.0,
            );
            let free = *self
                .lib
                .get::<Destroy>(b"SherpaOnnxDestroyOfflineRecognizerResult")?;
            let result = Handle::new(
                self.lib
                    .get::<unsafe extern "C" fn(Ptr) -> Ptr>(b"SherpaOnnxGetOfflineStreamResult")?(
                    stream.0,
                ),
                free,
            )?;
            let text = *result.0.cast::<Str>();
            ensure!(!text.is_null(), "转写结果为空");
            Ok(CStr::from_ptr(text).to_str()?.trim().to_owned())
        }
    }
    fn embed(&self, x: &[f32]) -> Result<Vec<f32>> {
        unsafe {
            let stream = self.stream(
                x,
                b"SherpaOnnxSpeakerEmbeddingExtractorCreateStream",
                b"SherpaOnnxOnlineStreamAcceptWaveform",
                b"SherpaOnnxDestroyOnlineStream",
            )?;
            self.lib
                .get::<unsafe extern "C" fn(Ptr)>(b"SherpaOnnxOnlineStreamInputFinished")?(
                stream.0,
            );
            ensure!(
                self.lib.get::<unsafe extern "C" fn(Ptr, Ptr) -> i32>(
                    b"SherpaOnnxSpeakerEmbeddingExtractorIsReady"
                )?(self.model.0, stream.0)
                    > 0,
                "有效人声不足"
            );
            let free = *self
                .lib
                .get::<Destroy>(b"SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding")?;
            let embedding = Handle::new(
                self.lib.get::<unsafe extern "C" fn(Ptr, Ptr) -> Ptr>(
                    b"SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding",
                )?(self.model.0, stream.0),
                free,
            )?;
            Ok(std::slice::from_raw_parts(embedding.0.cast::<f32>(), 192).to_vec())
        }
    }
}
pub struct SenseVoiceService(Model);
impl SenseVoiceService {
    pub fn new(model_dir: &Path, runtime_dir: &Path) -> Self {
        Self(Model::new(model_dir, runtime_dir, SENSE))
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
    pub fn transcribe(&self, x: &[f32]) -> Result<String> {
        self.0.run(x, Runtime::decode)
    }
    pub fn transcribe_segments(&self, x: &[f32]) -> Result<Vec<TranscribedUtterance>> {
        let mut out = vec![];
        for span in VoiceActivityDetector::new().detect(x) {
            let text = self.transcribe(&x[span.start_sample..span.end_sample])?;
            if !text.is_empty() {
                out.push(TranscribedUtterance {
                    start_ms: (span.start_sample / 16) as i64,
                    end_ms: (span.end_sample / 16) as i64,
                    text,
                })
            }
        }
        Ok(out)
    }
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranscribedUtterance {
    pub start_ms: i64,
    pub end_ms: i64,
    pub text: String,
}
#[derive(Clone, Debug, PartialEq)]
pub enum LiveUtteranceEvent {
    Volatile(TranscribedUtterance),
    Final(TranscribedUtterance, Vec<f32>),
}
#[derive(Default)]
pub struct LiveTranscriber {
    vad: VoiceActivityDetector,
    partial: Vec<f32>,
    audio: Vec<f32>,
    cursor: u64,
    silence: usize,
    last_preview: usize,
}
impl LiveTranscriber {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn push(
        &mut self,
        x: &[f32],
        service: &SenseVoiceService,
    ) -> Result<Vec<LiveUtteranceEvent>> {
        self.push_with(x, |a| service.transcribe(a))
    }
    pub fn push_with(
        &mut self,
        mut x: &[f32],
        mut decode: impl FnMut(&[f32]) -> Result<String>,
    ) -> Result<Vec<LiveUtteranceEvent>> {
        let mut out = vec![];
        while !x.is_empty() {
            let n = x.len().min(160 - self.partial.len());
            self.partial.extend_from_slice(&x[..n]);
            x = &x[n..];
            if self.partial.len() < 160 {
                break;
            }
            let active = self.vad.voiced(&self.partial);
            self.cursor += 160;
            if active || !self.audio.is_empty() {
                self.audio.extend_from_slice(&self.partial);
                self.silence = if active { 0 } else { self.silence + 160 };
            }
            self.partial.clear();
            let done = self.silence >= 450 * 16 || self.audio.len() >= 20 * 16000;
            if done || (active && self.audio.len() >= self.last_preview + 750 * 16) {
                if let Some(e) = self.emit(done, &mut decode)? {
                    out.push(e)
                }
            }
        }
        Ok(out)
    }
    fn emit(
        &mut self,
        done: bool,
        decode: &mut impl FnMut(&[f32]) -> Result<String>,
    ) -> Result<Option<LiveUtteranceEvent>> {
        let start_ms = ((self.cursor - self.audio.len() as u64) / 16) as i64;
        let end_ms = ((self.cursor - self.silence as u64) / 16) as i64;
        let text = decode(&self.audio);
        let mut samples = Vec::new();
        if done {
            self.audio.truncate(self.audio.len() - self.silence);
            samples = std::mem::take(&mut self.audio);
            self.silence = 0;
            self.last_preview = 0
        } else {
            self.last_preview = self.audio.len()
        }
        let text = text?;
        if text.is_empty() {
            return Ok(None);
        }
        let u = TranscribedUtterance {
            start_ms,
            end_ms,
            text,
        };
        Ok(Some(if done {
            LiveUtteranceEvent::Final(u, samples)
        } else {
            LiveUtteranceEvent::Volatile(u)
        }))
    }
    pub fn flush(&mut self, service: &SenseVoiceService) -> Result<Option<LiveUtteranceEvent>> {
        self.cursor += self.partial.len() as u64;
        if self.audio.is_empty() && !self.vad.voiced(&self.partial) {
            self.partial.clear();
            return Ok(None);
        }
        self.audio.append(&mut self.partial);
        self.emit(true, &mut |x| service.transcribe(x))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_pointer_width = "64")]
    #[test]
    fn matches_sherpa_1_12_14_header() {
        use std::mem::{offset_of, size_of};
        assert_eq!(size_of::<RecognizerConfig>(), 384);
        assert_eq!(offset_of!(RecognizerConfig, tokens), 96);
        assert_eq!(offset_of!(RecognizerConfig, threads), 104);
        assert_eq!(offset_of!(RecognizerConfig, sense_model), 152);
        assert_eq!(offset_of!(RecognizerConfig, method), 304);
        assert_eq!(size_of::<SpeakerConfig>(), 24);
    }

    #[tokio::test]
    async fn download_failure_keeps_existing_model() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("existing");
        std::fs::write(&path, b"original")?;
        let model = Model::new(
            dir.path(),
            dir.path(),
            &[Asset {
                name: "existing",
                url: "invalid",
                hash: "",
            }],
        );
        let mut progress = vec![];
        assert!(model.download(|p| progress.push(p)).await.is_err());
        assert_eq!(progress, [0.0]);
        assert!(matches!(model.status(), LocalModelStatus::Failed { .. }));
        assert_eq!(std::fs::read(path)?, b"original");
        Ok(())
    }

    #[test]
    fn idle_deadline_tracks_last_inference() {
        let now = Instant::now();
        let mut runtime = Some(((), now));
        assert_eq!(
            expire_idle(&mut runtime, now + Duration::from_secs(599)),
            Duration::from_secs(1)
        );
        assert!(runtime.is_some());
        expire_idle(&mut runtime, now + Duration::from_secs(600));
        assert!(runtime.is_none());
    }

    fn decode(_: &[f32]) -> Result<String> {
        Ok("你好".into())
    }
    #[test]
    fn live_boundaries() -> Result<()> {
        let mut l = LiveTranscriber::new();
        assert!(l.push_with(&vec![0.2; 11999], decode)?.is_empty());
        assert!(matches!(
            l.push_with(&[0.2], decode)?[..],
            [LiveUtteranceEvent::Volatile(_)]
        ));
        assert!(l.push_with(&vec![0.; 7199], decode)?.is_empty());
        assert_eq!(
            l.push_with(&[0.], decode)?,
            [LiveUtteranceEvent::Final(
                TranscribedUtterance {
                    start_ms: 0,
                    end_ms: 750,
                    text: "你好".into()
                },
                vec![0.2; 12000]
            )]
        );
        let events = l.push_with(&vec![0.3; 320000], decode)?;
        assert!(matches!(
            events.last(),
            Some(LiveUtteranceEvent::Final(
                TranscribedUtterance {
                    start_ms: 1200,
                    end_ms: 21200,
                    ..
                },
                _
            ))
        ));
        Ok(())
    }
    #[test]
    fn missing_runtime_and_delete() -> Result<()> {
        let d = tempfile::tempdir()?;
        let s = SenseVoiceService::new(d.path(), d.path());
        assert_eq!(s.status(), LocalModelStatus::NotDownloaded);
        assert!(s.transcribe(&[1.]).is_err());
        for asset in SENSE {
            std::fs::write(d.path().join(asset.name), b"x")?
        }
        assert!(s
            .transcribe(&[1.])
            .unwrap_err()
            .to_string()
            .contains("sherpa-onnx-c-api.dll"));
        s.delete()?;
        assert_eq!(s.status(), LocalModelStatus::NotDownloaded);
        Ok(())
    }
}
