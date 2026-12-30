use anyhow::{Context, Result};
use directories::BaseDirs;
use std::path::PathBuf;

#[derive(Clone, Debug)]
pub struct AppPaths {
    pub data_dir: PathBuf,
}

impl AppPaths {
    pub fn discover() -> Result<Self> {
        Self::resolve(
            std::env::var_os("EARPIECE_DATA_DIR").map(PathBuf::from),
            std::env::var_os("APPDATA").map(PathBuf::from),
        )
    }

    fn resolve(custom: Option<PathBuf>, roaming: Option<PathBuf>) -> Result<Self> {
        if let Some(path) = custom.filter(|p| !p.as_os_str().is_empty()) {
            return Ok(Self::new(path));
        }
        let root = roaming
            .filter(|p| !p.as_os_str().is_empty())
            .or_else(|| BaseDirs::new().map(|b| b.data_dir().to_owned()))
            .context("无法定位用户数据目录，请设置 EARPIECE_DATA_DIR")?;
        Ok(Self::new(root.join("Earpiece")))
    }

    pub fn new(data_dir: impl Into<PathBuf>) -> Self {
        Self {
            data_dir: data_dir.into(),
        }
    }
    pub fn database_path(&self) -> PathBuf {
        self.data_dir.join("earpiece.sqlite3")
    }
    pub fn recordings_dir(&self) -> PathBuf {
        self.data_dir.join("recordings")
    }
    pub fn transcripts_dir(&self) -> PathBuf {
        self.data_dir.join("transcripts")
    }
    pub fn models_dir(&self) -> PathBuf {
        self.data_dir.join("models")
    }
    pub fn sensevoice_dir(&self) -> PathBuf {
        self.models_dir().join("sensevoice")
    }
    pub fn campplus_dir(&self) -> PathBuf {
        self.models_dir().join("campplus")
    }
    pub fn runtime_dir(&self) -> PathBuf {
        self.data_dir.join("runtime")
    }
    pub fn default_skill_dir(&self) -> PathBuf {
        BaseDirs::new()
            .map(|b| b.home_dir().to_owned())
            .unwrap_or_else(|| self.data_dir.clone())
            .join(".agents")
            .join("skills")
            .join("earpiece")
    }

    /// Skill installation is explicit and separate from bootstrapping app data.
    pub fn ensure_all(&self) -> Result<()> {
        for dir in [
            self.recordings_dir(),
            self.transcripts_dir(),
            self.sensevoice_dir(),
            self.campplus_dir(),
            self.runtime_dir(),
        ] {
            std::fs::create_dir_all(&dir)
                .with_context(|| format!("无法创建目录 {}", dir.display()))?;
        }
        Ok(())
    }
}

#[test]
fn override_is_exact_and_creation_is_idempotent() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("数据 folder");
    let paths = AppPaths::resolve(Some(root.clone()), Some(tmp.path().into())).unwrap();
    assert_eq!(paths.database_path(), root.join("earpiece.sqlite3"));
    paths.ensure_all().unwrap();
    paths.ensure_all().unwrap();
    for dir in [
        "recordings",
        "transcripts",
        "models/sensevoice",
        "models/campplus",
        "runtime",
    ] {
        assert!(root.join(dir).is_dir());
    }
    assert_eq!(
        AppPaths::resolve(Some(PathBuf::new()), Some(root.clone()))
            .unwrap()
            .data_dir,
        root.join("Earpiece")
    );
    std::fs::write(paths.database_path(), b"").unwrap();
    assert!(AppPaths::new(paths.database_path()).ensure_all().is_err());
}
