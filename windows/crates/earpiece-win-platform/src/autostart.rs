use anyhow::Result;

#[cfg(any(windows, test))]
fn run_command(path: &str) -> Result<Vec<u16>> {
    anyhow::ensure!(
        !path.is_empty() && !path.contains(['"', '\0']),
        "无效的启动路径"
    );
    let data: Vec<_> = format!("\"{path}\"\0").encode_utf16().collect();
    anyhow::ensure!(data.len() <= 260, "开机启动命令过长");
    Ok(data)
}

#[cfg(windows)]
mod imp {
    use super::*;
    use windows::{
        core::{w, PCWSTR},
        Win32::{
            Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND},
            System::Registry::*,
        },
    };
    const RUN: PCWSTR = w!(r"Software\Microsoft\Windows\CurrentVersion\Run");
    const NAME: PCWSTR = w!("Earpiece");

    fn command() -> Result<Vec<u16>> {
        use anyhow::Context;
        run_command(
            std::env::current_exe()?
                .to_str()
                .context("启动路径包含无效 Unicode")?,
        )
    }

    pub fn set_launch_at_login(enabled: bool) -> Result<()> {
        if enabled {
            let cmd = command()?;
            // REG_SZ takes a byte count, including the trailing wide NUL.
            unsafe {
                RegSetKeyValueW(
                    HKEY_CURRENT_USER,
                    RUN,
                    NAME,
                    REG_SZ.0,
                    Some(cmd.as_ptr().cast()),
                    std::mem::size_of_val(cmd.as_slice()) as u32,
                )
            }
            .ok()?;
        } else {
            let status = unsafe { RegDeleteKeyValueW(HKEY_CURRENT_USER, RUN, NAME) };
            if !matches!(status, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) {
                status.ok()?;
            }
        }
        Ok(())
    }

    pub fn is_launch_at_login_enabled() -> Result<bool> {
        let mut buf = [0u16; 260];
        let mut bytes = std::mem::size_of_val(&buf) as u32;
        let status = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                RUN,
                NAME,
                RRF_RT_REG_SZ,
                None,
                Some(buf.as_mut_ptr().cast()),
                Some(&mut bytes),
            )
        };
        if matches!(status, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) {
            return Ok(false);
        }
        status.ok()?;
        Ok(buf[..bytes as usize / 2] == command()?)
    }
}

#[cfg(not(windows))]
mod imp {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    static ENABLED: AtomicBool = AtomicBool::new(false);
    pub fn set_launch_at_login(enabled: bool) -> Result<()> {
        ENABLED.store(enabled, Ordering::Relaxed);
        Ok(())
    }
    pub fn is_launch_at_login_enabled() -> Result<bool> {
        Ok(ENABLED.load(Ordering::Relaxed))
    }
}
pub use imp::*;

#[test]
fn quoted_unicode_command() {
    let data = run_command(r"C:\耳返 App\e.exe").unwrap();
    assert_eq!(
        String::from_utf16(&data).unwrap(),
        "\"C:\\耳返 App\\e.exe\"\0"
    );
    for bad in ["", "bad\0path", "foo\" --arg", &"x".repeat(260)] {
        assert!(run_command(bad).is_err());
    }
}

#[cfg(all(test, not(windows)))]
#[test]
fn simulated_login_toggle() {
    for enabled in [true, false, false] {
        set_launch_at_login(enabled).unwrap();
        assert_eq!(is_launch_at_login_enabled().unwrap(), enabled);
    }
}
