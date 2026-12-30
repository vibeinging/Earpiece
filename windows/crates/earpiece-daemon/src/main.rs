use earpiece_daemon::{DaemonRuntime, Result};
use earpiece_win_platform::AppPaths;
use std::{
    env,
    io::{self, BufRead, Write},
    sync::mpsc::{self, RecvTimeoutError},
    thread,
    time::{Duration, Instant},
};

fn resolve_paths() -> Result<AppPaths> {
    let mut args = env::args_os().skip(1);
    let mut data_dir = None;
    while let Some(arg) = args.next() {
        let s = arg.to_string_lossy();
        if s == "--data-dir" {
            let value = args.next().ok_or("缺少 --data-dir 参数值")?;
            data_dir = Some(value);
        } else if let Some(rest) = s.strip_prefix("--data-dir=") {
            if rest.is_empty() {
                return Err("缺少 --data-dir 参数值".into());
            }
            data_dir = Some(rest.into());
        } else {
            return Err(format!("未知参数: {s}").into());
        }
    }
    match data_dir {
        Some(dir) => Ok(AppPaths::new(dir)),
        None => Ok(AppPaths::discover()?),
    }
}

fn main() -> Result<()> {
    tracing_subscriber::fmt().with_writer(io::stderr).init();
    let mut runtime = DaemonRuntime::new(resolve_paths()?)?;
    if let Err(error) = runtime.boot_from_settings() {
        tracing::warn!("自动启动监听失败: {error}");
    }
    let (tx, rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        for line in io::stdin().lock().lines() {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let mut out = io::stdout().lock();
    let interval = Duration::from_millis(500);
    let mut next = Instant::now() + interval;
    loop {
        match rx.recv_timeout(next.saturating_duration_since(Instant::now())) {
            Ok(line) => {
                let (response, shutdown) = runtime.dispatch(&line?);
                writeln!(out, "{response}")?;
                out.flush()?;
                if shutdown {
                    break;
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => (),
        }
        if Instant::now() >= next {
            if let Err(error) = runtime.tick() {
                tracing::error!("录音中断: {error}");
            }
            next = Instant::now() + interval;
        }
    }
    runtime.stop()
}
