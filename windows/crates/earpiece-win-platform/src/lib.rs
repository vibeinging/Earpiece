//! Native Windows integration. Non-Windows builds support host-side tests.
mod autostart;
mod credentials;
mod hotkeys;
mod paths;
mod stealth;
mod updater;

pub use autostart::{is_launch_at_login_enabled, set_launch_at_login};
pub use credentials::CredentialStore;
pub use earpiece_types::*;
pub use hotkeys::{default_hotkeys, HotkeyAction, HotkeySpec};
pub use paths::AppPaths;
pub use stealth::{
    configure_floating_overlay_window, configure_stealth_hud_window, set_window_capture_excluded,
};
pub use updater::{compare_semver, ReleaseUpdater};

/// Only an explicitly unlocked, active session permits capture when lock protection is on.
#[cfg(windows)]
pub fn session_unlocked() -> bool {
    use windows::{core::PWSTR, Win32::System::RemoteDesktop::*};
    let mut buffer = PWSTR::null();
    let mut size = 0;
    unsafe {
        if WTSQuerySessionInformationW(
            WTS_CURRENT_SERVER_HANDLE,
            WTS_CURRENT_SESSION,
            WTSSessionInfoEx,
            &mut buffer,
            &mut size,
        )
        .is_err()
            || buffer.is_null()
        {
            return false;
        }
        // The WTS buffer belongs to the caller, including for unknown structure versions.
        let unlocked = size as usize >= std::mem::size_of::<WTSINFOEXW>() && {
            let info = &*buffer.0.cast::<WTSINFOEXW>();
            info.Level == 1
                && info.Data.WTSInfoExLevel1.SessionState == WTSActive
                && info.Data.WTSInfoExLevel1.SessionFlags == WTS_SESSIONSTATE_UNLOCK as i32
        };
        WTSFreeMemory(buffer.0.cast());
        unlocked
    }
}

#[cfg(not(windows))]
pub fn session_unlocked() -> bool {
    true
}

use chrono::{Datelike, Local, Timelike};
pub fn recording_allowed(s: &AppSettings, weekday: u8, minute: u16, unlocked: bool) -> bool {
    if s.pause_on_screen_lock && !unlocked {
        return false;
    }
    let w = &s.recording_schedule;
    if !w.enabled {
        return true;
    }
    let (start, end) = (w.start_minutes, w.end_minutes);
    if start >= 1440 || end >= 1440 {
        return false;
    }
    let today = w.weekdays.contains(&weekday);
    if start == end {
        today
    } else if start < end {
        today && (start..end).contains(&minute)
    } else {
        let yesterday = if weekday == 1 { 7 } else { weekday - 1 };
        (today && minute >= start) || (minute < end && w.weekdays.contains(&yesterday))
    }
}

pub fn allowed_now(s: &AppSettings) -> bool {
    let now = Local::now();
    recording_allowed(
        s,
        now.weekday().number_from_sunday() as u8,
        (now.hour() * 60 + now.minute()) as u16,
        !s.pause_on_screen_lock || session_unlocked(),
    )
}
