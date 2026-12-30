mod commands;
mod state;

use anyhow::{anyhow, Result};
use earpiece_win_platform::{default_hotkeys, AppPaths, HotkeyAction};
use state::AppState;
use tauri::{
    menu::{Menu, MenuItem},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Manager, RunEvent, WebviewWindow, WindowEvent,
};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};

fn window(app: &AppHandle, label: &str) -> Result<WebviewWindow> {
    app.get_webview_window(label)
        .ok_or_else(|| anyhow!("找不到窗口 {label}"))
}
fn show(app: &AppHandle, label: &str) -> Result<()> {
    let w = window(app, label)?;
    if label == "hud" {
        w.set_always_on_top(true)?
    }
    if w.is_minimized()? {
        w.unminimize()?
    }
    w.show()?;
    if matches!(label, "main" | "quick-note") {
        w.set_focus()?
    }
    Ok(())
}
fn visibility(app: &AppHandle, label: &str, visible: bool) -> Result<bool> {
    if visible {
        show(app, label)?
    } else {
        window(app, label)?.hide()?
    }
    Ok(visible)
}
fn toggle(app: &AppHandle, label: &str) -> Result<bool> {
    let w = window(app, label)?;
    visibility(app, label, !w.is_visible()? || w.is_minimized()?)
}
fn protect(_app: &AppHandle, state: &AppState, enabled: bool) -> Result<()> {
    #[cfg(windows)]
    let hwnd = window(_app, "hud")?.hwnd()?.0 as isize;
    #[cfg(not(windows))]
    let hwnd = 0;
    *state.stealth_status.write() =
        earpiece_win_platform::set_window_capture_excluded(hwnd, enabled)?;
    Ok(())
}
fn setup_windows(app: &AppHandle, state: &AppState) -> Result<()> {
    let s = state.store.load_settings();
    #[cfg(windows)]
    {
        use earpiece_win_platform::{
            configure_floating_overlay_window, configure_stealth_hud_window,
        };
        let hwnd = window(app, "hud")?.hwnd()?.0 as isize;
        if let Err(e) = configure_stealth_hud_window(hwnd) {
            tracing::warn!("隐形窗口初始化失败: {e}");
            configure_floating_overlay_window(hwnd)?;
        }
        for label in ["floating-todo", "quick-note", "tray"] {
            configure_floating_overlay_window(window(app, label)?.hwnd()?.0 as isize)?;
        }
    }
    if let Err(e) = protect(app, state, s.stealth_exclude_from_capture) {
        state.stealth_status.write().platform_note = e.to_string();
        tracing::warn!("无法防捕获: {e}");
    }
    if s.floating_todo_enabled {
        show(app, "floating-todo")?
    }
    if std::env::var("EARPIECE_SHOW_COPILOT").as_deref() == Ok("1") {
        show(app, "hud")?
    }
    Ok(())
}

fn action(app: &AppHandle, action: HotkeyAction) -> Result<()> {
    match action {
        HotkeyAction::ToggleStealthHud => {
            toggle(app, "hud")?;
        }
        HotkeyAction::ToggleRecording => {
            let app = app.clone();
            tauri::async_runtime::spawn_blocking(move || {
                if let Err(e) = app.state::<AppState>().toggle(&app) {
                    tracing::error!("录音切换失败: {e}")
                }
            });
        }
        HotkeyAction::QuickNote => {
            toggle(app, "quick-note")?;
        }
        HotkeyAction::GlobalSearch => {
            show(app, "main")?;
            state::emit(app, "earpiece://open-search", ());
        }
    }
    Ok(())
}
fn shortcuts(app: &AppHandle) {
    for key in default_hotkeys() {
        if let Err(e) = app
            .global_shortcut()
            .on_shortcut(key.accelerator, move |app, _, event| {
                if event.state == ShortcutState::Pressed {
                    if let Err(e) = action(app, key.action) {
                        tracing::warn!("快捷键执行失败: {e}")
                    }
                }
            })
        {
            tracing::warn!("无法注册 {}: {e}", key.accelerator)
        }
    }
}
fn tray(app: &AppHandle) -> Result<()> {
    let menu = Menu::new(app)?;
    for (id, title) in [
        ("main", "打开主窗口"),
        ("hud", "隐形提词小窗"),
        ("record", "开始/暂停录音"),
        ("quick-note", "速记"),
        ("quit", "退出"),
    ] {
        menu.append(&MenuItem::with_id(app, id, title, true, None::<&str>)?)?;
    }
    let icon = app
        .default_window_icon()
        .ok_or_else(|| anyhow!("缺少应用图标"))?;
    TrayIconBuilder::new()
        .icon(icon.clone())
        .tooltip("耳返 Earpiece")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| {
            let result = match event.id.as_ref() {
                "main" => show(app, "main"),
                "hud" => action(app, HotkeyAction::ToggleStealthHud),
                "record" => action(app, HotkeyAction::ToggleRecording),
                "quick-note" => action(app, HotkeyAction::QuickNote),
                "quit" => {
                    app.exit(0);
                    Ok(())
                }
                _ => Ok(()),
            };
            if let Err(e) = result {
                tracing::error!("托盘菜单: {e}")
            }
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                if let Err(e) = toggle(tray.app_handle(), "tray") {
                    tracing::warn!("托盘窗口: {e}")
                }
            }
        })
        .build(app)?;
    Ok(())
}

pub fn run() {
    let _ = tracing_subscriber::fmt().try_init();
    tauri::Builder::default()
        .register_asynchronous_uri_scheme_protocol("asset", |ctx, req, responder| {
            let root = ctx.app_handle().state::<AppState>().paths.recordings_dir();
            tauri::async_runtime::spawn_blocking(move || {
                let response = recording_response(&root, &req).unwrap_or_else(|_| {
                    let mut response = tauri::http::Response::default();
                    *response.status_mut() = tauri::http::StatusCode::NOT_FOUND;
                    response
                });
                responder.respond(response);
            });
        })
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .setup(|app| {
            app.manage(AppState::init(AppPaths::discover()?)?);
            let state = app.state::<AppState>();
            setup_windows(app.handle(), &state)?;
            tray(app.handle())?;
            shortcuts(app.handle());
            state.start_runtime_services(app.handle().clone());
            Ok(())
        })
        .on_window_event(|w, event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                if let Err(e) = w.hide() {
                    tracing::warn!("隐藏窗口: {e}")
                }
            }
        })
        .invoke_handler(tauri::generate_handler![
            commands::bootstrap_state,
            commands::get_timeline_day,
            commands::update_settings,
            commands::save_api_key,
            commands::delete_api_key,
            commands::test_llm_connection,
            commands::set_recording_mode,
            commands::toggle_recording,
            commands::set_mute_mic_listen_only,
            commands::set_peer_language_mode,
            commands::set_copilot_automation,
            commands::add_note,
            commands::delete_note,
            commands::summarize_conversation,
            commands::assign_segment_speaker,
            commands::list_todos,
            commands::add_manual_todo,
            commands::toggle_todo,
            commands::delete_todo,
            commands::search_all,
            commands::save_workspace_profile,
            commands::delete_workspace_profile,
            commands::activate_workspace_profile,
            commands::trigger_copilot_query,
            commands::send_agent_chat,
            commands::cancel_agent_chat,
            commands::clear_agent_chat,
            commands::download_sensevoice_model,
            commands::delete_sensevoice_model,
            commands::download_voiceprint_model,
            commands::enroll_self_voice,
            commands::export_agent_skill,
            commands::check_for_updates,
            commands::toggle_window,
            commands::set_stealth_protection,
            commands::get_chunk_audio_path,
            commands::retry_chunk_transcription,
            commands::quit_app
        ])
        .build(tauri::generate_context!())
        .expect("耳返初始化失败")
        .run(|app, event| {
            if let RunEvent::Exit = event {
                if let Err(e) = app.state::<AppState>().shutdown() {
                    tracing::error!("停止录音失败: {e}")
                }
            }
        });
}

// The desktop manifest does not include tauri/protocol-asset. Keep convertFileSrc
// working with a read-only handler confined to the managed recordings directory.
fn recording_response(
    root: &std::path::Path,
    req: &tauri::http::Request<Vec<u8>>,
) -> Result<tauri::http::Response<Vec<u8>>> {
    use std::io::{Read, Seek, SeekFrom};
    use tauri::http::{header, Method, Response};
    anyhow::ensure!(
        matches!(*req.method(), Method::GET | Method::HEAD),
        "仅支持读取"
    );
    // convertFileSrc encodes the whole path as one URI component.
    let encoded = req
        .uri()
        .path()
        .strip_prefix('/')
        .ok_or_else(|| anyhow!("无效路径"))?;
    let url = tauri::Url::parse(&format!("asset://localhost/?file={encoded}"))?;
    let (_, path) = url
        .query_pairs()
        .next()
        .ok_or_else(|| anyhow!("路径为空"))?;
    let path = std::path::Path::new(path.as_ref()).canonicalize()?;
    anyhow::ensure!(
        path.starts_with(root.canonicalize()?)
            && path.extension().is_some_and(|e| e == "wav")
            && path.is_file(),
        "录音不存在"
    );
    let mut file = std::fs::File::open(path)?;
    let size = file.metadata()?.len();
    let mut response = Response::builder()
        .header(header::CONTENT_TYPE, "audio/wav")
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CACHE_CONTROL, "no-store");
    let len = if let Some(range) = req.headers().get(header::RANGE) {
        let Some((start, end)) = range.to_str().ok().and_then(|v| byte_range(v, size)) else {
            return Ok(response
                .status(416)
                .header(header::CONTENT_RANGE, format!("bytes */{size}"))
                .body(vec![])?);
        };
        file.seek(SeekFrom::Start(start))?;
        response = response
            .status(206)
            .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{size}"));
        end - start + 1
    } else {
        size
    };
    let mut body = vec![];
    if req.method() != Method::HEAD {
        file.take(len).read_to_end(&mut body)?;
    }
    Ok(response.header(header::CONTENT_LENGTH, len).body(body)?)
}

fn byte_range(value: &str, size: u64) -> Option<(u64, u64)> {
    let (a, b) = value.strip_prefix("bytes=")?.split_once('-')?;
    let last = size.checked_sub(1)?;
    let start = if a.is_empty() {
        size.saturating_sub(b.parse().ok()?)
    } else {
        a.parse().ok()?
    };
    let end = if b.is_empty() || a.is_empty() {
        last
    } else {
        last.min(b.parse().ok()?)
    };
    (start <= end).then_some((start, end))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn playback_ranges_and_scope() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().join("录音");
        std::fs::create_dir(&root)?;
        let path = root.join("声音 1.wav");
        std::fs::write(&path, b"RIFFabcd")?;
        let req = tauri::http::Request::builder()
            .uri(format!(
                "http://asset.localhost/{}",
                tauri::Url::parse_with_params(
                    "http://localhost",
                    [("file", path.to_string_lossy())]
                )?
                .query()
                .unwrap()
                .trim_start_matches("file=")
                .replace('+', "%20")
            ))
            .header("Range", "bytes=1-3")
            .body(vec![])?;
        let resp = recording_response(&root, &req)?;
        assert_eq!(resp.status(), 206);
        assert_eq!(resp.headers()["Content-Range"], "bytes 1-3/8");
        assert_eq!(resp.body(), b"IFF");
        assert!(recording_response(&temp.path().join("other"), &req).is_err());
        assert_eq!(byte_range("bytes=7-", 8), Some((7, 7)));
        assert_eq!(byte_range("bytes=-3", 8), Some((5, 7)));
        assert_eq!(byte_range("bytes=8-", 8), None);
        Ok(())
    }
}
