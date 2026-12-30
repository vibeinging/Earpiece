use anyhow::{ensure, Result};
use std::path::Path;

#[derive(Clone, Debug)]
pub struct CredentialStore {
    #[cfg(not(windows))]
    dir: std::path::PathBuf,
}

impl CredentialStore {
    /// Windows uses the current user's credential vault, independent of data_dir.
    pub fn new(data_dir: impl AsRef<Path>) -> Self {
        #[cfg(windows)]
        let _ = data_dir;
        Self {
            #[cfg(not(windows))]
            dir: data_dir.as_ref().join(".credentials"),
        }
    }

    pub fn save_api_key(&self, key: &str) -> Result<()> {
        ensure!(
            !key.trim().is_empty() && !key.contains(['\0', '\r', '\n']),
            "API Key 为空或包含无效字符"
        );
        ensure!(key.len() <= 2560, "API Key 超过 Windows 凭据长度限制");
        self.write(key)
    }
}

#[cfg(windows)]
mod vault {
    use super::*;
    use windows::{
        core::{w, PCWSTR, PWSTR},
        Win32::{Foundation::ERROR_NOT_FOUND, Security::Credentials::*},
    };
    const TARGET: PCWSTR = w!("Earpiece/LlmApiKey");

    struct Credential(*mut CREDENTIALW);
    impl Drop for Credential {
        fn drop(&mut self) {
            // CredReadW allocates the entire result, including its blob, as one block.
            unsafe {
                CredFree(self.0.cast());
            }
        }
    }

    impl CredentialStore {
        pub(super) fn write(&self, key: &str) -> Result<()> {
            // Generic credentials store opaque bytes. CredWriteW copies them synchronously.
            let entry = CREDENTIALW {
                Type: CRED_TYPE_GENERIC,
                TargetName: PWSTR(TARGET.as_ptr().cast_mut()),
                CredentialBlob: key.as_ptr().cast_mut(),
                CredentialBlobSize: key.len() as u32,
                Persist: CRED_PERSIST_LOCAL_MACHINE,
                ..Default::default()
            };
            unsafe { CredWriteW(&entry, 0) }?;
            Ok(())
        }

        pub fn load_api_key(&self) -> Result<Option<String>> {
            let mut ptr = std::ptr::null_mut();
            if let Err(err) = unsafe { CredReadW(TARGET, CRED_TYPE_GENERIC, 0, &mut ptr) } {
                if err.code() == ERROR_NOT_FOUND.to_hresult() {
                    return Ok(None);
                }
                return Err(err.into());
            }
            ensure!(!ptr.is_null(), "Windows 返回空凭据");
            let owned = Credential(ptr);
            let entry = unsafe { &*owned.0 };
            ensure!(
                !entry.CredentialBlob.is_null()
                    && (1..=CRED_MAX_CREDENTIAL_BLOB_SIZE).contains(&entry.CredentialBlobSize),
                "Windows 凭据格式无效"
            );
            // Copy before the guard frees the backing allocation.
            let bytes = unsafe {
                std::slice::from_raw_parts(entry.CredentialBlob, entry.CredentialBlobSize as usize)
            };
            Ok(Some(std::str::from_utf8(bytes)?.to_owned()))
        }

        pub fn delete_api_key(&self) -> Result<()> {
            if let Err(err) = unsafe { CredDeleteW(TARGET, CRED_TYPE_GENERIC, 0) } {
                if err.code() != ERROR_NOT_FOUND.to_hresult() {
                    return Err(err.into());
                }
            }
            Ok(())
        }
    }
}

#[cfg(unix)]
mod local {
    use super::*;
    use std::{
        fs::{self, DirBuilder, OpenOptions},
        io::{ErrorKind, Write},
        os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    };

    impl CredentialStore {
        fn check_dir(&self) -> Result<bool> {
            match self.dir.symlink_metadata() {
                Ok(meta) => {
                    ensure!(
                        meta.is_dir() && meta.mode() & 0o077 == 0,
                        "凭据目录必须是私有目录"
                    );
                    Ok(true)
                }
                Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
                Err(e) => Err(e.into()),
            }
        }

        pub(super) fn write(&self, key: &str) -> Result<()> {
            if !self.check_dir()? {
                DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(&self.dir)?;
                ensure!(self.check_dir()?, "无法创建凭据目录");
            }
            let tmp = self.dir.join(format!("key-{}.tmp", std::process::id()));
            let mut file = OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&tmp)?;
            let result = (|| {
                file.write_all(key.as_bytes())?;
                file.sync_all()?;
                fs::rename(&tmp, self.dir.join("LlmApiKey"))
            })();
            if result.is_err() {
                let _ = fs::remove_file(tmp);
            }
            Ok(result?)
        }

        pub fn load_api_key(&self) -> Result<Option<String>> {
            if !self.check_dir()? {
                return Ok(None);
            }
            let path = self.dir.join("LlmApiKey");
            match path.symlink_metadata() {
                Ok(meta) => ensure!(
                    meta.is_file() && meta.nlink() == 1 && meta.mode() & 0o077 == 0,
                    "凭据文件权限无效"
                ),
                Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
                Err(e) => return Err(e.into()),
            }
            Ok(Some(fs::read_to_string(path)?))
        }

        pub fn delete_api_key(&self) -> Result<()> {
            if self.check_dir()? {
                if let Err(e) = fs::remove_file(self.dir.join("LlmApiKey")) {
                    if e.kind() != ErrorKind::NotFound {
                        return Err(e.into());
                    }
                }
            }
            Ok(())
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    #[test]
    fn private_round_trip_and_idempotent_delete() {
        let tmp = tempfile::tempdir().unwrap();
        let store = CredentialStore::new(tmp.path());
        assert_eq!(store.load_api_key().unwrap(), None);
        for value in ["测试", "replacement"] {
            store.save_api_key(value).unwrap();
            assert_eq!(store.load_api_key().unwrap().as_deref(), Some(value));
        }
        for bad in [" ", "a\nb", &"x".repeat(2561)] {
            assert!(store.save_api_key(bad).is_err());
        }
        assert_eq!(
            store.load_api_key().unwrap().as_deref(),
            Some("replacement")
        );
        store.delete_api_key().unwrap();
        store.delete_api_key().unwrap();
        assert_eq!(store.load_api_key().unwrap(), None);
    }

    #[test]
    fn refuses_symlink_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let store = CredentialStore::new(tmp.path());
        std::os::unix::fs::symlink(tmp.path(), &store.dir).unwrap();
        assert!(store.save_api_key("test").is_err());
        assert!(store.load_api_key().is_err());
        assert!(store.delete_api_key().is_err());
    }
}
