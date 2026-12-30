use crate::{ActiveMeeting, MeetingApp};
use anyhow::Result;
use std::time::{Duration, Instant};
fn exe(path: &str) -> String {
    path.rsplit(['/', '\\'])
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase()
}
pub fn is_ignored_media_process(path: &str) -> bool {
    matches!(
        exe(path).as_str(),
        "cloudmusic.exe"
            | "qqmusic.exe"
            | "spotify.exe"
            | "applemusic.exe"
            | "vlc.exe"
            | "potplayermini64.exe"
    )
}
pub fn match_meeting_process(path: &str) -> Option<MeetingApp> {
    use MeetingApp::*;
    Some(match exe(path).as_str() {
        "wemeetapp.exe" => TencentMeeting,
        "feishu.exe" | "lark.exe" => Feishu,
        "wechat.exe" | "weixin.exe" => WeChat,
        "wxwork.exe" => WeCom,
        "zoom.exe" => Zoom,
        "ms-teams.exe" | "teams.exe" => Teams,
        "dingtalk.exe" => DingTalk,
        "qq.exe" => Qq,
        "slack.exe" => Slack,
        "discord.exe" => Discord,
        _ => return None,
    })
}

#[derive(Default)]
pub struct WindowsMeetingDetector {
    last: Option<(ActiveMeeting, Instant)>,
}
impl WindowsMeetingDetector {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn poll(&mut self) -> Result<Option<ActiveMeeting>> {
        #[cfg(windows)]
        let sessions = active_sessions()?;
        #[cfg(not(windows))]
        let sessions = vec![];
        Ok(self.update_sessions(&sessions, Instant::now()))
    }
    pub fn update(&mut self, sessions: &[(u32, String)], now: Instant) -> Option<ActiveMeeting> {
        self.update_sessions(
            &sessions
                .iter()
                .map(|(pid, name)| (*pid, name.clone(), false))
                .collect::<Vec<_>>(),
            now,
        )
    }
    // The third field distinguishes capture from render. Only output PIDs are
    // suitable targets for process loopback, even for multi-process apps.
    fn update_sessions(
        &mut self,
        sessions: &[(u32, String, bool)],
        now: Instant,
    ) -> Option<ActiveMeeting> {
        let active: Vec<_> = sessions
            .iter()
            .filter(|(pid, _, _)| *pid != 0)
            .filter_map(|(pid, name, capture)| Some((*pid, match_meeting_process(name)?, *capture)))
            .collect();
        let matches: Vec<_> = active
            .iter()
            .filter(|(_, app, capture)| {
                !capture
                    && (matches!(app, MeetingApp::Zoom | MeetingApp::TencentMeeting)
                        || active
                            .iter()
                            .any(|(_, other, input)| *input && app == other))
            })
            .map(|(pid, app, _)| (*pid, *app))
            .collect();
        if let Some(&(_, app)) = matches
            .iter()
            .find(|(_, a)| self.last.as_ref().is_some_and(|(m, _)| m.app == *a))
            .or(matches.first())
        {
            let mut pids: Vec<_> = matches
                .iter()
                .filter(|(_, a)| *a == app)
                .map(|(pid, _)| *pid)
                .collect();
            pids.sort_unstable();
            pids.dedup();
            self.last = Some((
                ActiveMeeting {
                    app,
                    display_name: app.display_name().into(),
                    pids,
                    window_title: None,
                },
                now,
            ));
        } else if self
            .last
            .as_ref()
            .is_some_and(|(_, t)| now.saturating_duration_since(*t) >= Duration::from_secs(6))
        {
            self.last = None
        }
        self.last.as_ref().map(|(m, _)| m.clone())
    }
}

#[cfg(windows)]
fn active_sessions() -> Result<Vec<(u32, String, bool)>> {
    use windows::{
        core::{Interface, PWSTR},
        Win32::{
            Foundation::CloseHandle,
            Media::Audio::*,
            System::{Com::CLSCTX_ALL, Threading::*},
        },
    };
    let _com = crate::wasapi::win::Apartment::new()?;
    let mut result = vec![];
    unsafe {
        let enumerator = crate::wasapi::win::enumerator()?;
        for direction in [eCapture, eRender] {
            let devices = enumerator.EnumAudioEndpoints(direction, DEVICE_STATE_ACTIVE)?;
            for i in 0..devices.GetCount()? {
                let Ok(sessions) = devices
                    .Item(i)
                    .and_then(|d| d.Activate::<IAudioSessionManager2>(CLSCTX_ALL, None))
                    .and_then(|m| m.GetSessionEnumerator())
                else {
                    continue;
                };
                for j in 0..sessions.GetCount()? {
                    let Ok(s) = sessions
                        .GetSession(j)
                        .and_then(|s| s.cast::<IAudioSessionControl2>())
                    else {
                        continue;
                    };
                    if s.GetState().ok() != Some(AudioSessionStateActive) {
                        continue;
                    }
                    let Ok(pid) = s.GetProcessId() else { continue };
                    if pid == 0 || pid == std::process::id() {
                        continue;
                    }
                    let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
                    else {
                        continue;
                    };
                    let mut buf = [0u16; 32768];
                    let mut n = buf.len() as u32;
                    let status = QueryFullProcessImageNameW(
                        handle,
                        PROCESS_NAME_WIN32,
                        PWSTR(buf.as_mut_ptr()),
                        &mut n,
                    );
                    let _ = CloseHandle(handle);
                    if status.is_ok() {
                        result.push((
                            pid,
                            String::from_utf16_lossy(&buf[..n as usize]),
                            direction == eCapture,
                        ))
                    }
                }
            }
        }
    }
    Ok(result)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn chat_requires_both_directions_and_dedicated_meetings_allow_muted_join() {
        let mut detector = WindowsMeetingDetector::new();
        let t = Instant::now();
        let voice = (42, "WeChat.exe".to_string(), false);
        let mic = (43, "WeChat.exe".to_string(), true);
        assert!(detector.update(&[(42, "WeChat.exe".into())], t).is_none());
        assert!(detector
            .update_sessions(std::slice::from_ref(&mic), t)
            .is_none());
        assert!(detector
            .update_sessions(&[voice.clone(), (9, "Slack.exe".into(), true)], t)
            .is_none());
        assert_eq!(
            detector
                .update_sessions(&[voice.clone(), mic], t)
                .unwrap()
                .pids,
            [42]
        );
        assert!(detector
            .update_sessions(&[voice], t + Duration::from_secs(6))
            .is_none());
        assert_eq!(
            detector.update(&[(5, "Zoom.exe".into())], t).unwrap().app,
            MeetingApp::Zoom
        );
    }
    #[test]
    fn process_and_grace() {
        for name in [
            "cloudmusic",
            "QQMusic",
            "Spotify",
            "AppleMusic",
            "vlc",
            "PotPlayerMini64",
        ] {
            let path = format!("{name}.exe");
            assert!(is_ignored_media_process(&path));
            assert!(match_meeting_process(&path).is_none());
        }
        assert!(match_meeting_process("fakezoom.exe").is_none());
        let mut detector = WindowsMeetingDetector::new();
        let t = Instant::now();
        let m = detector
            .update_sessions(
                &[
                    (3, r"C:\bin\Feishu.EXE".into(), false),
                    (4, "Lark.exe".into(), true),
                    (2, "Lark.exe".into(), false),
                    (2, "Lark.exe".into(), false),
                ],
                t,
            )
            .unwrap();
        assert_eq!(m.pids, [2, 3]);
        assert_eq!(m.app, MeetingApp::Feishu);
        assert!(detector
            .update(&[], t + Duration::from_millis(5999))
            .is_some());
        assert!(detector.update(&[], t + Duration::from_secs(6)).is_none());
    }
}
