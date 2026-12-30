use anyhow::Result;
use earpiece_types::StealthWindowStatus;

/// Pass the live top-level HWND as an isize on its owning UI thread.
pub fn configure_stealth_hud_window(hwnd: isize) -> Result<StealthWindowStatus> {
    let status = set_window_capture_excluded(hwnd, true)?;
    configure_floating_overlay_window(hwnd)?;
    Ok(status)
}

/// Apply non-activating tool-window styles. Capture policy is independent.
pub fn configure_floating_overlay_window(hwnd: isize) -> Result<()> {
    #[cfg(windows)]
    native::style(hwnd)?;
    #[cfg(not(windows))]
    let _ = hwnd;
    Ok(())
}

pub fn set_window_capture_excluded(hwnd: isize, enabled: bool) -> Result<StealthWindowStatus> {
    #[cfg(windows)]
    {
        native::protect(hwnd, enabled)
    }
    #[cfg(not(windows))]
    {
        let _ = (hwnd, enabled);
        Ok(StealthWindowStatus {
            supported: false,
            active: false,
            platform_note: "当前平台不支持 Windows 窗口捕获保护".into(),
        })
    }
}

#[cfg(windows)]
mod native {
    use super::*;
    use anyhow::{ensure, Context};
    use windows::Win32::{
        Foundation::{GetLastError, SetLastError, ERROR_SUCCESS, HWND},
        Graphics::Dwm::*,
        UI::WindowsAndMessaging::*,
    };

    pub(super) fn protect(raw: isize, enabled: bool) -> Result<StealthWindowStatus> {
        ensure!(raw != 0, "无效的窗口句柄");
        let hwnd = HWND(raw as _);
        let affinity = if enabled {
            WDA_EXCLUDEFROMCAPTURE
        } else {
            WDA_NONE
        };
        let mut actual = 0;
        // Both calls use a borrowed window handle. The output lives through the call.
        unsafe {
            SetWindowDisplayAffinity(hwnd, affinity).context("设置窗口捕获保护失败")?;
            GetWindowDisplayAffinity(hwnd, &mut actual).context("读取窗口捕获保护失败")?;
        }
        ensure!(actual == affinity.0, "系统未应用请求的窗口捕获策略");
        Ok(StealthWindowStatus {
            supported: true,
            active: enabled,
            platform_note: if enabled {
                "已开启 Windows 捕获保护，部分录屏工具可能仍可捕获窗口"
            } else {
                "已关闭 Windows 捕获保护"
            }
            .into(),
        })
    }

    pub(super) fn style(raw: isize) -> Result<()> {
        ensure!(raw != 0, "无效的窗口句柄");
        let hwnd = HWND(raw as _);
        // Zero is also a valid previous style. Clear the thread error before each call.
        unsafe {
            SetLastError(ERROR_SUCCESS);
            let old = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
            if old == 0 {
                GetLastError().ok()?;
            }
            let new = (old & !(WS_EX_APPWINDOW.0 as isize))
                | (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE).0 as isize;
            SetLastError(ERROR_SUCCESS);
            if SetWindowLongPtrW(hwnd, GWL_EXSTYLE, new) == 0 {
                GetLastError().ok()?;
            }
            SetWindowPos(
                hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED,
            )?;
        }
        // Older DWM versions may reject either attribute independently.
        for (attr, value) in [
            (DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND.0),
            (DWMWA_SYSTEMBACKDROP_TYPE, DWMSBT_TRANSIENTWINDOW.0),
        ] {
            if let Err(error) = unsafe {
                DwmSetWindowAttribute(
                    hwnd,
                    attr,
                    (&value as *const i32).cast(),
                    std::mem::size_of_val(&value) as u32,
                )
            } {
                tracing::debug!(?error, attribute = attr.0, "DWM effect unavailable");
            }
        }
        Ok(())
    }
}

#[cfg(all(test, not(windows)))]
#[test]
fn host_never_claims_protection() {
    let status = configure_stealth_hud_window(1).unwrap();
    assert!(!status.supported && !status.active);
    assert!(!set_window_capture_excluded(1, false).unwrap().active);
}
