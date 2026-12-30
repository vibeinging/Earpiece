use anyhow::{ensure, Context, Result};
use earpiece_types::UpdateCheckResult;
use serde::Deserialize;
use std::{cmp::Ordering, time::Duration};

const LATEST: &str = "https://api.github.com/repos/vibeinging/Earpiece/releases/latest";

#[derive(Debug, Clone)]
pub struct ReleaseUpdater {
    current_version: String,
}

impl ReleaseUpdater {
    pub fn new(current_version: impl Into<String>) -> Self {
        Self {
            current_version: current_version.into(),
        }
    }

    pub async fn check_for_updates(&self) -> Result<UpdateCheckResult> {
        let release = reqwest::Client::builder()
            .user_agent(concat!("Earpiece/", env!("CARGO_PKG_VERSION")))
            .timeout(Duration::from_secs(20))
            .build()?
            .get(LATEST)
            .header("Accept", "application/vnd.github+json")
            .send()
            .await
            .context("无法访问 GitHub Releases")?
            .error_for_status()?
            .json::<Release>()
            .await
            .context("无法解析 GitHub 发布信息")?;
        self.evaluate(release, std::env::consts::ARCH)
    }

    fn evaluate(&self, release: Release, arch: &str) -> Result<UpdateCheckResult> {
        let latest = normalize(&release.tag_name);
        ensure!(
            parse(latest).is_some() && parse(&self.current_version).is_some(),
            "无法识别版本号"
        );
        let download_url = release
            .assets
            .into_iter()
            .filter_map(|asset| {
                asset
                    .rank(arch)
                    .map(|rank| (rank, asset.browser_download_url))
            })
            .min()
            .map(|(_, url)| url);
        Ok(UpdateCheckResult {
            current_version: self.current_version.clone(),
            latest_version: latest.to_owned(),
            has_update: compare_semver(latest, &self.current_version).is_gt(),
            release_url: release.html_url,
            download_url,
            notes: release.body.unwrap_or_default(),
        })
    }
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    html_url: String,
    body: Option<String>,
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
}

impl Asset {
    fn rank(&self, arch: &str) -> Option<u8> {
        let name = self
            .name
            .to_ascii_lowercase()
            .replace("x86_64", "x64")
            .replace("x86-64", "x64");
        let tokens: Vec<_> = name.split(|c: char| !c.is_ascii_alphanumeric()).collect();
        let x64 = tokens.iter().any(|t| matches!(*t, "x64" | "amd64"));
        let arm = tokens.iter().any(|t| matches!(*t, "arm64" | "aarch64"));
        if !matches!(
            (arch, x64, arm),
            ("x86_64" | "x64", true, false) | ("aarch64" | "arm64", false, true)
        ) || tokens
            .iter()
            .any(|t| matches!(*t, "x86" | "i686" | "ia32" | "uninstall" | "portable"))
            || !self.browser_download_url.starts_with("https://github.com/")
        {
            return None;
        }
        match name.rsplit_once('.')?.1 {
            "exe" if tokens.contains(&"setup") || tokens.contains(&"nsis") => Some(0),
            "msi" => Some(1),
            "exe" => Some(2),
            _ => None,
        }
    }
}

fn normalize(version: &str) -> &str {
    let trimmed = version.trim();
    trimmed.strip_prefix(['v', 'V']).unwrap_or(trimmed)
}

fn numeric(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}
fn valid_parts(s: &str) -> bool {
    s.split('.').all(|part| {
        !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    })
}

fn parse(version: &str) -> Option<([&str; 3], Option<&str>)> {
    let version = normalize(version);
    let core = match version.split_once('+') {
        Some((base, meta)) if valid_parts(meta) => base,
        Some(_) => return None,
        None => version,
    };
    let (core, pre) = match core.split_once('-') {
        Some((base, pre)) if valid_parts(pre) => (base, Some(pre)),
        Some(_) => return None,
        None => (core, None),
    };
    let mut parts = ["0"; 3];
    for (i, part) in core.split('.').enumerate() {
        if !numeric(part) {
            return None;
        }
        *parts.get_mut(i)? = part;
    }
    Some((parts, pre))
}

fn compare_part(a: &str, b: &str) -> Ordering {
    match (numeric(a), numeric(b)) {
        (true, true) => {
            let (a, b) = (a.trim_start_matches('0'), b.trim_start_matches('0'));
            a.len().cmp(&b.len()).then_with(|| a.cmp(b))
        }
        (true, false) => Ordering::Less,
        (false, true) => Ordering::Greater,
        _ => a.cmp(b),
    }
}

/// Numeric core, then SemVer prerelease precedence. Missing core parts default to zero.
pub fn compare_semver(a: &str, b: &str) -> Ordering {
    let ((left, lpre), (right, rpre)) = match (parse(a), parse(b)) {
        (Some(l), Some(r)) => (l, r),
        (Some(_), None) => return Ordering::Greater,
        (None, Some(_)) => return Ordering::Less,
        _ => return a.cmp(b),
    };
    for (a, b) in left.into_iter().zip(right) {
        let order = compare_part(a, b);
        if !order.is_eq() {
            return order;
        }
    }
    match (lpre, rpre) {
        (None, None) => Ordering::Equal,
        (None, _) => Ordering::Greater,
        (_, None) => Ordering::Less,
        (Some(a), Some(b)) => {
            let (a, b) = (a.split('.'), b.split('.'));
            for (l, r) in a.clone().zip(b.clone()) {
                let order = compare_part(l, r);
                if !order.is_eq() {
                    return order;
                }
            }
            a.count().cmp(&b.count())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn version_precedence() {
        let ordered = [
            "0.9.99",
            "0.10.0",
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-rc.2",
            "1.0.0-rc.10",
            "v1.0.0",
            "1.0.1",
        ];
        for pair in ordered.windows(2) {
            assert!(compare_semver(pair[0], pair[1]).is_lt());
            assert!(compare_semver(pair[1], pair[0]).is_gt());
        }
        assert_eq!(compare_semver("V2.1", "2.1.0+build.9"), Ordering::Equal);
    }

    fn release() -> Release {
        let assets = ["app_x64.msi","app_arm64.msi","app_x86_64-setup.exe","app_arm64.exe.sig","app_x64_arm64.exe","app_x64.dmg","app_x86.exe","app_arm64_portable.exe"]
            .map(|name|serde_json::json!({"name":name,"browser_download_url":format!("https://github.com/{name}")}));
        serde_json::from_value(serde_json::json!({"tag_name":"v1.0.1","body":null,"html_url":"https://github.com/release","assets":assets})).unwrap()
    }

    #[test]
    fn selects_matching_installer_without_cross_arch_fallback() {
        let updater = ReleaseUpdater::new("1.0.0");
        for (arch, name) in [
            ("x86_64", "app_x86_64-setup.exe"),
            ("aarch64", "app_arm64.msi"),
        ] {
            let result = updater.evaluate(release(), arch).unwrap();
            assert_eq!(
                result.download_url,
                Some(format!("https://github.com/{name}"))
            );
            assert_eq!(result.latest_version, "1.0.1");
            assert!(result.has_update && result.notes.is_empty());
        }
        assert!(updater
            .evaluate(release(), "x86")
            .unwrap()
            .download_url
            .is_none());
        let mut rel = release();
        rel.assets.remove(1);
        let result = ReleaseUpdater::new("1.0.1").evaluate(rel, "arm64").unwrap();
        assert!(!result.has_update && result.download_url.is_none());
    }

    #[test]
    fn rejects_fake_extension_and_non_github_url() {
        let mut asset = Asset {
            name: "app_arm64_setup-exe".into(),
            browser_download_url: "https://github.com/release".into(),
        };
        assert_eq!(asset.rank("aarch64"), None);
        asset.name = "app_arm64_setup.exe".into();
        asset.browser_download_url = "https://github.com.example.org/release".into();
        assert_eq!(asset.rank("aarch64"), None);
    }

    #[test]
    fn invalid_tag_is_an_error() {
        let mut rel = release();
        rel.tag_name = "nightly".into();
        assert!(ReleaseUpdater::new("1.0.0").evaluate(rel, "x64").is_err());
    }
}
