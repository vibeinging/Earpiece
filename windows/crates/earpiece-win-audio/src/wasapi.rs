use crate::AudioDeviceInfo;
use anyhow::{ensure, Result};
use std::{
    collections::VecDeque,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};
pub const SAMPLE_RATE: u32 = 16000;
#[derive(Debug, Clone, Default)]
pub struct AudioFrameBatch {
    pub mic: Vec<f32>,
    pub system: Vec<f32>,
}
#[derive(Debug, Clone)]
pub struct DualTrackCaptureConfig {
    pub mic_device_id: Option<String>,
    pub output_device_id: Option<String>,
    pub process_id: Option<u32>,
    pub capture_system: bool,
    pub mute_mic_listen_only: bool,
}
impl Default for DualTrackCaptureConfig {
    fn default() -> Self {
        Self {
            mic_device_id: None,
            output_device_id: None,
            process_id: None,
            capture_system: true,
            mute_mic_listen_only: false,
        }
    }
}
#[derive(Default)]
pub struct DualTrackRingMixer {
    mic: VecDeque<f32>,
    system: VecDeque<f32>,
}
impl DualTrackRingMixer {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn push(&mut self, mic: &[f32], system: &[f32]) {
        for (queue, data) in [(&mut self.mic, mic), (&mut self.system, system)] {
            queue.extend(data);
            queue.drain(..queue.len().saturating_sub(SAMPLE_RATE as usize));
        }
    }
    pub fn take(&mut self, frames: usize) -> AudioFrameBatch {
        let read = |q: &mut VecDeque<f32>| {
            (0..frames)
                .map(|_| q.pop_front().unwrap_or_default())
                .collect()
        };
        AudioFrameBatch {
            mic: read(&mut self.mic),
            system: read(&mut self.system),
        }
    }
}
/// Integrate each source sample over its overlap with the output interval.
/// Keep the fractional frame between WASAPI packets (notably at 44.1 kHz).
#[derive(Default)]
struct Resampler {
    used: u32,
    sum: f64,
}
impl Resampler {
    fn feed(&mut self, input: &[f32], rate: u32, channels: u16) -> Vec<f32> {
        let mut out = vec![];
        if channels == 0 || rate == 0 {
            return out;
        }
        for frame in input.chunks_exact(channels as usize) {
            let x = frame.iter().sum::<f32>() / channels as f32;
            let mut remaining = SAMPLE_RATE;
            while remaining > 0 {
                let n = (rate - self.used).min(remaining);
                self.sum += x as f64 * n as f64;
                self.used += n;
                remaining -= n;
                if self.used == rate {
                    out.push((self.sum / rate as f64) as f32);
                    self.used = 0;
                    self.sum = 0.;
                }
            }
        }
        out
    }
}
pub fn resample_to_16k_mono(input: &[f32], sample_rate: u32, channels: u16) -> Vec<f32> {
    Resampler::default().feed(input, sample_rate, channels)
}
pub fn list_audio_devices() -> Result<Vec<AudioDeviceInfo>> {
    #[cfg(windows)]
    {
        win::devices()
    }
    #[cfg(not(windows))]
    {
        Ok([true, false]
            .map(|is_input| AudioDeviceInfo {
                id: if is_input { "mock-mic" } else { "mock-system" }.into(),
                name: if is_input {
                    "模拟麦克风"
                } else {
                    "模拟系统声音"
                }
                .into(),
                is_default: true,
                is_input,
            })
            .into())
    }
}
pub struct WasapiDualTrackRecorder {
    stop: mpsc::Sender<()>,
    worker: Option<thread::JoinHandle<Result<()>>>,
}
impl WasapiDualTrackRecorder {
    /// The callback runs on the capture thread. Queue long-running work elsewhere.
    pub fn start(
        config: DualTrackCaptureConfig,
        mut callback: impl FnMut(AudioFrameBatch) + Send + 'static,
    ) -> Result<Self> {
        ensure!(
            !config.mute_mic_listen_only || config.capture_system,
            "未启用任何录音轨道"
        );
        let (stop, rx) = mpsc::channel();
        let (ready, startup) = mpsc::channel();
        let worker = thread::Builder::new()
            .name("earpiece-wasapi".into())
            .spawn(move || -> Result<()> {
                #[cfg(windows)]
                let _com = win::Apartment::new()?;
                #[cfg(windows)]
                let mut system = if config.capture_system {
                    Some(win::Track::system(&config)?)
                } else {
                    None
                };
                #[cfg(windows)]
                let mut mic = if config.mute_mic_listen_only {
                    None
                } else {
                    Some(win::Track::endpoint(true, config.mic_device_id.as_deref())?)
                };
                let mut mixer = DualTrackRingMixer::new();
                ready.send(())?;
                let mut next = Instant::now() + Duration::from_millis(40);
                while let Err(mpsc::RecvTimeoutError::Timeout) =
                    rx.recv_timeout(Duration::from_millis(5))
                {
                    #[cfg(windows)]
                    {
                        let l = mic
                            .as_mut()
                            .map(win::Track::read)
                            .transpose()?
                            .unwrap_or_default();
                        let r = match system.as_mut() {
                            None => Vec::new(),
                            Some(track) => track.read_system(config.output_device_id.as_deref())?,
                        };
                        mixer.push(&l, &r);
                    }
                    if Instant::now() >= next {
                        callback(mixer.take(320));
                        next += Duration::from_millis(20);
                        if next.elapsed() > Duration::from_secs(1) {
                            next = Instant::now()
                        }
                    }
                }
                Ok(())
            })?;
        let mut recorder = Self {
            stop,
            worker: Some(worker),
        };
        if startup.recv().is_err() {
            recorder.stop()?;
            anyhow::bail!("录音初始化失败")
        }
        Ok(recorder)
    }
    pub fn stop(&mut self) -> Result<()> {
        let _ = self.stop.send(());
        if let Some(worker) = self.worker.take() {
            if worker.thread().id() != thread::current().id() {
                worker
                    .join()
                    .map_err(|_| anyhow::anyhow!("录音线程异常退出"))??
            }
        }
        Ok(())
    }
    pub fn is_running(&self) -> bool {
        self.worker.as_ref().is_some_and(|w| !w.is_finished())
    }
}
impl Drop for WasapiDualTrackRecorder {
    fn drop(&mut self) {
        if let Err(e) = self.stop() {
            tracing::error!("录音停止 {e}")
        }
    }
}

#[cfg(windows)]
pub(crate) mod win {
    use super::*;
    use anyhow::Context;
    use std::{
        ffi::c_void,
        mem::{size_of, ManuallyDrop},
        sync::atomic::{AtomicU32, Ordering},
    };
    use windows::{
        core::{
            imp, IUnknown, IUnknown_Vtbl, Interface, GUID, HRESULT, HSTRING, PCWSTR, PROPVARIANT,
        },
        Win32::{
            Devices::FunctionDiscovery::PKEY_Device_FriendlyName,
            Foundation::*,
            Media::Audio::*,
            System::{Com::*, Variant::VT_BLOB},
        },
    };
    pub struct Apartment;
    impl Apartment {
        pub fn new() -> Result<Self> {
            unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).ok()? };
            Ok(Self)
        }
    }
    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe { CoUninitialize() }
        }
    }
    pub fn enumerator() -> Result<IMMDeviceEnumerator> {
        Ok(unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)? })
    }
    fn id(device: &IMMDevice) -> Result<String> {
        unsafe {
            let ptr = device.GetId()?;
            let s = ptr.to_string();
            CoTaskMemFree(Some(ptr.0.cast()));
            Ok(s?)
        }
    }
    pub fn devices() -> Result<Vec<AudioDeviceInfo>> {
        let _com = Apartment::new()?;
        let e = enumerator()?;
        let mut out = vec![];
        unsafe {
            for flow in [eCapture, eRender] {
                let default = e
                    .GetDefaultAudioEndpoint(flow, eConsole)
                    .ok()
                    .and_then(|d| id(&d).ok());
                let list = e.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE)?;
                for i in 0..list.GetCount()? {
                    let device = list.Item(i)?;
                    let id = id(&device)?;
                    let name = device
                        .OpenPropertyStore(STGM_READ)
                        .and_then(|s| s.GetValue(&PKEY_Device_FriendlyName))
                        .map(|v| v.to_string())
                        .unwrap_or_else(|_| id.clone());
                    out.push(AudioDeviceInfo {
                        is_default: default.as_ref() == Some(&id),
                        id,
                        name,
                        is_input: flow == eCapture,
                    });
                }
            }
        }
        Ok(out)
    }

    // windows 0.58's optional "implement" feature is absent in the shared manifest.
    // This agile COM sink only signals completion. The MTA owner retrieves the client.
    #[repr(C)]
    struct Completion {
        vt: &'static IActivateAudioInterfaceCompletionHandler_Vtbl,
        refs: AtomicU32,
        tx: mpsc::Sender<()>,
    }
    impl Completion {
        const TABLE: IActivateAudioInterfaceCompletionHandler_Vtbl =
            IActivateAudioInterfaceCompletionHandler_Vtbl {
                base__: IUnknown_Vtbl {
                    QueryInterface: Self::query,
                    AddRef: Self::retain,
                    Release: Self::release,
                },
                ActivateCompleted: Self::complete,
            };
        unsafe extern "system" fn query(
            p: *mut c_void,
            iid: *const GUID,
            out: *mut *mut c_void,
        ) -> HRESULT {
            if out.is_null() || iid.is_null() {
                return E_POINTER;
            }
            *out = std::ptr::null_mut();
            if *iid == IUnknown::IID
                || *iid == IActivateAudioInterfaceCompletionHandler::IID
                || *iid == imp::IAgileObject::IID
            {
                Self::retain(p);
                *out = p;
                S_OK
            } else {
                E_NOINTERFACE
            }
        }
        unsafe extern "system" fn retain(p: *mut c_void) -> u32 {
            (*p.cast::<Self>()).refs.fetch_add(1, Ordering::Relaxed) + 1
        }
        unsafe extern "system" fn release(p: *mut c_void) -> u32 {
            let n = (*p.cast::<Self>()).refs.fetch_sub(1, Ordering::AcqRel) - 1;
            if n == 0 {
                drop(Box::from_raw(p.cast::<Self>()))
            }
            n
        }
        unsafe extern "system" fn complete(p: *mut c_void, _: *mut c_void) -> HRESULT {
            let _ = (*p.cast::<Self>()).tx.send(());
            S_OK
        }
    }
    fn process_client(pid: u32) -> Result<IAudioClient> {
        ensure!(pid != 0, "无效会议进程");
        let (tx, rx) = mpsc::channel();
        let sink = Box::new(Completion {
            vt: &Completion::TABLE,
            refs: AtomicU32::new(1),
            tx,
        });
        unsafe {
            let handler =
                IActivateAudioInterfaceCompletionHandler::from_raw(Box::into_raw(sink).cast());
            let mut params = AUDIOCLIENT_ACTIVATION_PARAMS {
                ActivationType: AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
                Anonymous: AUDIOCLIENT_ACTIVATION_PARAMS_0 {
                    ProcessLoopbackParams: AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS {
                        TargetProcessId: pid,
                        ProcessLoopbackMode: PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE,
                    },
                },
            };
            let mut raw: imp::PROPVARIANT = std::mem::zeroed();
            raw.Anonymous.Anonymous.vt = VT_BLOB.0;
            raw.Anonymous.Anonymous.Anonymous.blob = imp::BLOB {
                cbSize: size_of::<AUDIOCLIENT_ACTIVATION_PARAMS>() as u32,
                pBlobData: std::ptr::addr_of_mut!(params).cast(),
            };
            // Borrowed BLOB points to stack storage, so PropVariantClear must not free it.
            let variant = ManuallyDrop::new(PROPVARIANT::from_raw(raw));
            let op = ActivateAudioInterfaceAsync(
                VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
                &IAudioClient::IID,
                Some(&*variant),
                &handler,
            )?;
            rx.recv_timeout(Duration::from_secs(3))?;
            let mut hr = E_FAIL;
            let mut object = None;
            op.GetActivateResult(&mut hr, &mut object)?;
            hr.ok()?;
            Ok(object.context("未取得进程回环接口")?.cast()?)
        }
    }
    pub struct Track {
        process: bool,
        capture: IAudioCaptureClient,
        client: IAudioClient,
        rate: u32,
        channels: u16,
        bits: u16,
        float: bool,
        resampler: Resampler,
    }
    impl Track {
        pub fn system(config: &DualTrackCaptureConfig) -> Result<Self> {
            if let Some(pid) = config.process_id {
                let pcm = WAVEFORMATEX {
                    wFormatTag: 1,
                    nChannels: 2,
                    nSamplesPerSec: 44100,
                    nAvgBytesPerSec: 176400,
                    nBlockAlign: 4,
                    wBitsPerSample: 16,
                    cbSize: 0,
                };
                match process_client(pid).and_then(|c| unsafe { Self::open(c, &pcm, true, true) }) {
                    Ok(t) => return Ok(t),
                    Err(e) => tracing::warn!("进程回环不可用，切换系统回环 {e}"),
                }
            }
            Self::endpoint(false, config.output_device_id.as_deref())
        }
        pub fn endpoint(input: bool, id: Option<&str>) -> Result<Self> {
            unsafe {
                let e = enumerator()?;
                let device = match id {
                    Some(s) => e.GetDevice(PCWSTR(HSTRING::from(s).as_ptr()))?,
                    None => {
                        e.GetDefaultAudioEndpoint(if input { eCapture } else { eRender }, eConsole)?
                    }
                };
                let client: IAudioClient = device.Activate(CLSCTX_ALL, None)?;
                let fmt = client.GetMixFormat()?;
                let result = Self::open(client, fmt, !input, false);
                CoTaskMemFree(Some(fmt.cast()));
                result
            }
        }
        // SAFETY: format must point to the complete buffer described by cbSize,
        // including any bytes beyond the WAVEFORMATEX prefix.
        unsafe fn open(
            client: IAudioClient,
            format: *const WAVEFORMATEX,
            loopback: bool,
            process: bool,
        ) -> Result<Self> {
            let fmt = &*format;
            let bits = fmt.wBitsPerSample;
            let channels = fmt.nChannels;
            let rate = fmt.nSamplesPerSec;
            let mut tag = fmt.wFormatTag as u32;
            if tag == 0xfffe && fmt.cbSize >= 22 {
                // GetMixFormat allocates the full extensible format including the subtype.
                tag = unsafe {
                    std::ptr::read_unaligned(format.cast::<WAVEFORMATEXTENSIBLE>())
                        .SubFormat
                        .data1
                };
            }
            ensure!(
                channels > 0
                    && rate > 0
                    && fmt.nBlockAlign as u32 == channels as u32 * bits as u32 / 8
                    && ((tag == 3 && bits == 32) || (tag == 1 && matches!(bits, 16 | 24 | 32))),
                "不支持的 WASAPI 采样格式"
            );
            let mut flags = if loopback {
                AUDCLNT_STREAMFLAGS_LOOPBACK
            } else {
                0
            };
            if process {
                flags |= AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
            }
            unsafe {
                client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 1_000_000, 0, format, None)?;
                let capture = client.GetService()?;
                client.Start()?;
                Ok(Self {
                    process,
                    capture,
                    client,
                    rate,
                    channels,
                    bits,
                    float: tag == 3,
                    resampler: Resampler::default(),
                })
            }
        }
        pub fn read_system(&mut self, device: Option<&str>) -> Result<Vec<f32>> {
            match self.read() {
                Err(e) if self.process => {
                    tracing::warn!("进程回环中断，切换系统回环 {e}");
                    *self = Self::endpoint(false, device)?;
                    Ok(Vec::new())
                }
                result => result,
            }
        }
        pub fn read(&mut self) -> Result<Vec<f32>> {
            let mut data = Vec::new();
            unsafe {
                while self.capture.GetNextPacketSize()? > 0 {
                    let (mut ptr, mut frames, mut flags) = (std::ptr::null_mut(), 0, 0);
                    self.capture
                        .GetBuffer(&mut ptr, &mut frames, &mut flags, None, None)?;
                    let n = frames as usize * self.channels as usize;
                    if flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 || ptr.is_null() {
                        data.resize(data.len() + n, 0.)
                    } else {
                        let width = self.bits as usize / 8;
                        for b in std::slice::from_raw_parts(ptr, n * width).chunks_exact(width) {
                            data.push(match width {
                                2 => i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.,
                                3 => i32::from_le_bytes([0, b[0], b[1], b[2]]) as f32 / 2147483648.,
                                _ if self.float => f32::from_le_bytes(b.try_into().unwrap()),
                                _ => i32::from_le_bytes(b.try_into().unwrap()) as f32 / 2147483648.,
                            });
                        }
                    }
                    self.capture.ReleaseBuffer(frames)?;
                }
            }
            Ok(self.resampler.feed(&data, self.rate, self.channels))
        }
    }
    impl Drop for Track {
        fn drop(&mut self) {
            unsafe {
                let _ = self.client.Stop();
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resamples_across_packets() {
        let mut r = Resampler::default();
        let x = vec![0.25; 44100];
        let y: Vec<_> = x.chunks(137).flat_map(|v| r.feed(v, 44100, 1)).collect();
        assert_eq!(y, vec![0.25; 16000]);
        assert_eq!(resample_to_16k_mono(&[1., -1.], 16000, 2), [0.]);
    }
    #[test]
    fn missing_input_is_silent() {
        let mut mixer = DualTrackRingMixer::new();
        mixer.push(&[], &[1., 2.]);
        let out = mixer.take(3);
        assert_eq!(out.mic, [0.; 3]);
        assert_eq!(out.system, [1., 2., 0.]);
    }
    #[cfg(not(windows))]
    #[test]
    fn mock_start_stop() -> Result<()> {
        let (tx, rx) = mpsc::channel();
        let mut r = WasapiDualTrackRecorder::start(
            DualTrackCaptureConfig {
                mute_mic_listen_only: true,
                ..Default::default()
            },
            move |b| {
                let _ = tx.send(b);
            },
        )?;
        assert_eq!(rx.recv_timeout(Duration::from_secs(2))?.mic, vec![0.; 320]);
        r.stop()?;
        r.stop()
    }
}
