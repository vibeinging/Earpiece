//! Windows WASAPI dual-track capture, meeting detection, chunk writer, VAD, SenseVoice ONNX, and CAM++ voiceprints.
pub use earpiece_types::*;
mod asr;
mod chunk_writer;
mod meeting_detector;
mod vad;
mod voiceprint;
mod wasapi;

pub use asr::{
    LiveTranscriber, LiveUtteranceEvent, SenseVoiceService, TranscribedUtterance,
    IDLE_UNLOAD_SECONDS,
};
pub use chunk_writer::{read_wav_channels_16k, visit_recording, ChunkWriter, SealedChunk};
pub use meeting_detector::{
    is_ignored_media_process, match_meeting_process, WindowsMeetingDetector,
};
pub use vad::{SpeechSpan, VoiceActivityDetector};
pub use voiceprint::{
    cosine_similarity, l2_normalize, labeled_segment, VoiceprintMatch, VoiceprintService,
};
pub use wasapi::{
    list_audio_devices, resample_to_16k_mono, AudioFrameBatch, DualTrackCaptureConfig,
    DualTrackRingMixer, WasapiDualTrackRecorder, SAMPLE_RATE,
};
