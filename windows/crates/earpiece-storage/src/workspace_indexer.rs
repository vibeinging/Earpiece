use crate::{store::pinned, FastSearchTokenizer as Tokens};
use earpiece_types::*;
use globset::{Glob, GlobMatcher};
use parking_lot::{Mutex, RwLock};
use regex::{RegexBuilder, RegexSetBuilder};
use std::{
    fs::File,
    io::{BufRead, BufReader, Read},
    path::{Component, Path, PathBuf},
    sync::Arc,
    time::Instant,
};
use walkdir::WalkDir;

#[derive(Default)]
pub struct WorkspaceIndexer {
    build: Mutex<()>,
    state: RwLock<Arc<Snapshot>>,
}
#[derive(Default)]
struct Snapshot {
    roots: Vec<String>,
    brief: Option<WorkspaceBrief>,
}
fn blocked(name: &str) -> bool {
    let n = name.trim_end_matches([' ', '.']).to_ascii_lowercase();
    n.starts_with(".env")
        || n.starts_with("id_rsa")
        || n.starts_with("id_ed25519")
        || n.contains("secret")
        || n.contains("credential")
        || n.contains([':', '\\', '\0'])
        || matches!(
            n.as_str(),
            "" | ".git"
                | ".hg"
                | ".svn"
                | ".build"
                | "build"
                | "deriveddata"
                | "dist"
                | "node_modules"
                | "venv"
                | ".venv"
                | "__pycache__"
                | "pods"
                | "vendor"
                | ".next"
                | "target"
                | ".netrc"
                | ".ssh"
                | ".aws"
                | ".npmrc"
        )
        || matches!(
            n.rsplit('.').next(),
            Some("pem" | "key" | "p12" | "pfx" | "keystore" | "jks")
        )
}
fn safe(path: &Path) -> bool {
    path.components().all(|c| match c {
        Component::Normal(n) => n.to_str().is_some_and(|s| !blocked(s)),
        Component::ParentDir => false,
        _ => true,
    })
}
fn kind(name: &str) -> Option<WorkspaceChunkKind> {
    use WorkspaceChunkKind::*;
    let lower = name.to_ascii_lowercase();
    Some(match lower.rsplit('.').next()? {
        "md" | "mdx" | "markdown" | "txt" | "rst" | "html" | "htm" | "readme" => Doc,
        "json" | "yaml" | "yml" | "toml" | "ini" | "xml" | "plist" | "conf" | "properties"
        | "jsonc" => Config,
        "swift" | "m" | "mm" | "h" | "hpp" | "c" | "cpp" | "cc" | "cs" | "go" | "rs" | "java"
        | "kt" | "py" | "rb" | "js" | "jsx" | "ts" | "tsx" | "mjs" | "vue" | "sql" | "sh"
        | "bash" | "zsh" | "php" | "scala" | "dart" | "css" | "scss" | "ps1" | "bat" | "lua"
        | "svelte" | "dockerfile" | "makefile" => Code,
        _ => return None,
    })
}
fn invalid(reason: impl ToString) -> EarpieceError {
    EarpieceError::InvalidArgument(reason.to_string())
}
fn matcher(pattern: &str) -> Result<GlobMatcher> {
    Glob::new(pattern)
        .map(|g| g.compile_matcher())
        .map_err(invalid)
}
fn linked(entry: &walkdir::DirEntry) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if entry
            .metadata()
            .map_or(true, |m| m.file_attributes() & 0x400 != 0)
        {
            return true;
        }
    }
    entry.path_is_symlink()
}
fn prefix(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

impl WorkspaceIndexer {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn clear(&self) {
        let _guard = self.build.lock();
        *self.state.write() = Arc::default();
    }
    pub fn index(
        &self,
        profile: &CopilotWorkspaceProfile,
        historical_hits: &[HistoricalMeetingHit],
        max_brief_chars: usize,
    ) -> WorkspaceBrief {
        let _guard = self.build.lock();
        let start = Instant::now();
        let mut state = Snapshot::default();
        for path in &profile.folder_paths {
            let p = Path::new(path);
            if !p.is_absolute() || !safe(p) || p.is_symlink() {
                continue;
            }
            let Ok(root) = p.canonicalize() else { continue };
            if !root.is_dir() || !safe(&root) {
                continue;
            }
            let path = root.to_string_lossy().into_owned();
            if !state.roots.contains(&path) {
                state.roots.push(path);
            }
        }
        let mut labels = vec![];
        let mut modules = vec![];
        let mut count = 0;
        let mut context = vec![format!("目标：{}", prefix(&profile.session_goal, 500))];
        for h in historical_hits
            .iter()
            .filter(|h| {
                pinned(
                    &profile.pinned_meeting_keys,
                    &h.day,
                    h.conversation_start_ms,
                )
            })
            .take(4)
        {
            context.push(format!(
                "置顶会议：{} {} {}",
                h.day,
                prefix(&h.title, 60),
                prefix(&h.snippet, 180)
            ));
        }

        for (base, entry, name) in state.entries(None, usize::MAX).into_iter().flatten() {
            let depth = entry.depth();
            if entry.file_type().is_dir() {
                if depth <= 2 && modules.len() < 24 {
                    modules.push(format!("{name}/"));
                }
                continue;
            }
            count += 1;
            let stem = entry
                .path()
                .file_stem()
                .unwrap_or_default()
                .to_string_lossy();
            if labels.len() < 32 && !labels.iter().any(|l| l == &stem) {
                labels.push(prefix(&stem, 40));
            }
            if depth == 1
                && matches!(
                    entry.file_name().to_ascii_lowercase().to_str(),
                    Some("readme" | "readme.md" | "readme.txt")
                )
            {
                if let Ok(file) = open(base, entry.path()) {
                    let mut bytes = vec![];
                    if file.take(4096).read_to_end(&mut bytes).is_ok() && !bytes.contains(&0) {
                        if let Some(line) = String::from_utf8_lossy(&bytes)
                            .lines()
                            .map(str::trim)
                            .find(|l| !l.is_empty() && !l.starts_with('#'))
                        {
                            context.push(format!("{name}：{}", prefix(line, 180)));
                        }
                    }
                }
            }
        }
        if !modules.is_empty() {
            context.push(format!("目录与模块：{}", modules.join("、")));
        }
        if !labels.is_empty() {
            context.push(format!("文件名：{}", labels.join("、")));
        }
        let mut prompt_context = prefix(&context.join("\n"), max_brief_chars);
        prompt_context.truncate(prompt_context.floor_char_boundary(2047.min(prompt_context.len())));
        let brief = WorkspaceBrief {
            profile_id: Some(profile.id.clone()),
            profile_name: profile.name.clone(),
            prompt_context,
            glossary_terms: labels,
            indexed_file_count: count,
            indexed_chunk_count: 0,
            build_elapsed_ms: start.elapsed().as_millis() as i64,
        };
        state.brief = Some(brief.clone());
        *self.state.write() = Arc::new(state);
        brief
    }
}

fn open(base: &Path, path: &Path) -> Result<File> {
    if !path.starts_with(base) || !safe(path) || path.canonicalize()? != path || !path.is_file() {
        return Err(invalid("路径不可访问"));
    }
    Ok(File::open(path)?)
}

fn lines(file: File) -> impl Iterator<Item = String> {
    BufReader::new(file)
        .lines()
        .map_while(std::result::Result::ok)
        .take_while(|s| !s.contains('\0'))
}

impl Snapshot {
    fn label(&self, base: &Path) -> String {
        if self.roots.len() == 1 {
            return String::new();
        }
        base.file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("root")
            .to_owned()
    }

    fn resolve(&self, path: &str) -> Result<(&Path, PathBuf, String)> {
        let raw = path.trim();
        let p = Path::new(raw.strip_prefix('@').unwrap_or(raw));
        if !safe(p) {
            return Err(invalid("禁止访问此路径"));
        }
        for root in &self.roots {
            let base = Path::new(root);
            let label = self.label(base);
            let prefix = if p.is_absolute() {
                base
            } else {
                Path::new(&label)
            };
            let Ok(rel) = p.strip_prefix(prefix) else {
                continue;
            };
            if !rel
                .components()
                .all(|c| matches!(c, Component::Normal(_) | Component::CurDir))
            {
                return Err(invalid("禁止访问此路径"));
            }
            let full = base.join(rel);
            if full.canonicalize()? != full {
                return Err(invalid("路径不可访问"));
            }
            let name = Path::new(&label)
                .join(rel)
                .to_string_lossy()
                .replace('\\', "/");
            return Ok((base, full, name));
        }
        Err(invalid("路径不在工作区内"))
    }

    fn entries(
        &self,
        path: Option<&str>,
        depth: usize,
    ) -> Result<impl Iterator<Item = (&Path, walkdir::DirEntry, String)>> {
        let starts = match path.map(str::trim) {
            None | Some("" | ".") => self
                .roots
                .iter()
                .map(|r| (Path::new(r), PathBuf::from(r)))
                .collect::<Vec<_>>(),
            Some(p) => {
                let (base, full, _) = self.resolve(p)?;
                vec![(base, full)]
            }
        };
        Ok(starts.into_iter().flat_map(move |(base, start)| {
            let label = self.label(base);
            WalkDir::new(start)
                .follow_root_links(false)
                .max_depth(depth)
                .sort_by_file_name()
                .into_iter()
                .filter_entry(|e| !linked(e) && safe(e.path()))
                .flatten()
                .filter_map(move |e| {
                    if e.path() == base
                        || !(e.file_type().is_dir()
                            || e.file_type().is_file() && kind(e.file_name().to_str()?).is_some())
                    {
                        return None;
                    }
                    let name = Path::new(&label)
                        .join(e.path().strip_prefix(base).ok()?)
                        .to_string_lossy()
                        .replace('\\', "/");
                    Some((base, e, name))
                })
        }))
    }
    fn files(
        &self,
        path: Option<&str>,
        glob: Option<&str>,
    ) -> Result<impl Iterator<Item = (&Path, PathBuf, String)>> {
        let glob = glob.map(matcher).transpose()?;
        let dir = match path {
            Some(p) if !matches!(p.trim(), "" | ".") => self.resolve(p)?.1,
            _ => PathBuf::new(),
        };
        Ok(self
            .entries(path, usize::MAX)?
            .filter_map(move |(base, e, name)| {
                if !e.file_type().is_file() {
                    return None;
                }
                let rel = e.path().strip_prefix(&dir).unwrap_or(e.path());
                if glob
                    .as_ref()
                    .is_some_and(|g| !g.is_match(rel) && !g.is_match(&name))
                {
                    return None;
                }
                Some((base, e.into_path(), name))
            }))
    }
}
impl WorkspaceProvider for WorkspaceIndexer {
    fn current_brief(&self) -> Option<WorkspaceBrief> {
        self.state.read().brief.clone()
    }
    fn primary_root(&self) -> Option<String> {
        self.state.read().roots.first().cloned()
    }
    fn search_workspace(&self, query: &str, limit: usize) -> Vec<WorkspaceSearchHit> {
        if limit == 0 {
            return vec![];
        }
        let state = self.state.read().clone();
        let q = Tokens::tokenize_query(query);

        let terms: Vec<_> = q
            .terms
            .iter()
            .filter(|t| !t.starts_with("u:") || q.bigrams.is_empty())
            .take(32)
            .collect();
        if terms.is_empty() {
            return vec![];
        }
        let Ok(re) = RegexSetBuilder::new(
            terms
                .iter()
                .map(|t| regex::escape(t.trim_start_matches("u:"))),
        )
        .case_insensitive(true)
        .build() else {
            return vec![];
        };
        let mut hits: Vec<WorkspaceSearchHit> = vec![];
        let Ok(files) = state.files(None, None) else {
            return hits;
        };
        for (base, path, name) in files {
            let Ok(file) = open(base, &path) else {
                continue;
            };
            let filename = re.matches(&name);
            for (i, line) in lines(file).enumerate() {
                let found = re.matches(&line);
                if !found.matched_any() && (i != 0 || !filename.matched_any()) {
                    continue;
                }
                let matched_terms: Vec<_> = terms
                    .iter()
                    .enumerate()
                    .filter(|(j, _)| found.matched(*j) || filename.matched(*j))
                    .map(|(_, t)| (*t).clone())
                    .collect();
                let score = matched_terms
                    .iter()
                    .map(|t| if q.exact_symbols.contains(t) { 3. } else { 1. })
                    .sum::<f64>();
                let pos = hits.partition_point(|h| h.score >= score);
                if pos >= limit {
                    continue;
                }
                let n = i + 1;
                hits.insert(
                    pos,
                    WorkspaceSearchHit {
                        citation: format!("{name}:{n}-{n}"),
                        score,
                        matched_terms,
                        chunk: WorkspaceChunk {
                            id: format!("{}#L{n}", path.display()),
                            root_path: base.to_string_lossy().into_owned(),
                            relative_path: name.clone(),
                            absolute_path: path.to_string_lossy().into_owned(),
                            kind: kind(&name).unwrap(),
                            heading_or_symbol: String::new(),
                            start_line: n,
                            end_line: n,
                            snippet: prefix(&line, 2000),
                            symbols: Default::default(),
                        },
                    },
                );
                hits.truncate(limit);
            }
        }
        hits
    }
    fn read_lines(&self, path: &str, offset: usize, limit: usize) -> Result<FileReadResult> {
        let state = self.state.read().clone();

        let (base, full, key) = state.resolve(path)?;
        if kind(&key).is_none() {
            return Err(invalid("请选择文本文件"));
        }
        let mut total_lines = 0;
        let start = offset.max(1);
        let mut output = String::new();
        let mut end = start;
        let mut truncated = false;
        for line in BufReader::new(open(base, &full)?).lines() {
            let line = line?;
            if line.contains('\0') {
                return Err(invalid("请选择文本文件"));
            }
            total_lines += 1;
            if truncated || total_lines < start || total_lines - start >= limit.clamp(1, 500) {
                continue;
            }
            let row = format!("L{total_lines}: {line}");
            if output.len() + row.len() + 1 > 32768 {
                if output.is_empty() {
                    output.push_str(&row[..row.floor_char_boundary(32768.min(row.len()))]);
                }
                truncated = true;
                continue;
            }
            if !output.is_empty() {
                output.push('\n');
            }
            output.push_str(&row);
            end = total_lines;
        }
        if start > total_lines.max(1) {
            return Err(invalid("起始行超出文件范围"));
        }
        if total_lines == 0 {
            output = "(empty file)".into();
        }
        Ok(FileReadResult {
            output,
            citation: format!("{key}:{start}-{end}"),
            total_lines,
            truncated: truncated || end < total_lines,
        })
    }
    fn grep(
        &self,
        pattern: &str,
        subpath: Option<&str>,
        glob: Option<&str>,
        ignore_case: bool,
        literal: bool,
        limit: usize,
    ) -> Result<Vec<GrepMatch>> {
        let state = self.state.read().clone();
        let pattern = if literal {
            regex::escape(pattern)
        } else {
            pattern.into()
        };
        let re = RegexBuilder::new(&pattern)
            .case_insensitive(ignore_case)
            .build()
            .map_err(invalid)?;
        let mut out = vec![];
        for (base, full, path) in state.files(subpath, glob)? {
            let Ok(file) = open(base, &full) else {
                continue;
            };
            for (i, line) in lines(file).enumerate() {
                if out.len() >= limit {
                    return Ok(out);
                }
                if re.is_match(&line) {
                    out.push(GrepMatch {
                        relative_path: path.clone(),
                        line_number: i + 1,
                        line: prefix(&line, 2000),
                    });
                }
            }
        }
        Ok(out)
    }
    fn find_files(&self, glob: &str, subpath: Option<&str>, limit: usize) -> Result<Vec<String>> {
        let state = self.state.read().clone();

        let selected = state.files(subpath, Some(glob))?;
        Ok(selected.take(limit).map(|(_, _, name)| name).collect())
    }
    fn list_dir(&self, subpath: Option<&str>, limit: usize) -> Result<Vec<DirEntrySummary>> {
        let state = self.state.read().clone();
        if subpath.is_none_or(|p| matches!(p.trim(), "" | ".")) && state.roots.len() > 1 {
            return Ok(state
                .roots
                .iter()
                .take(limit)
                .map(|r| DirEntrySummary {
                    name: state.label(Path::new(r)),
                    is_dir: true,
                    size_bytes: 0,
                })
                .collect());
        }
        if let Some(p) = subpath {
            if !state.resolve(p)?.1.is_dir() {
                return Err(invalid("请选择目录"));
            }
        }
        let entries = state.entries(subpath, 1)?;
        Ok(entries
            .filter(|(_, e, _)| e.depth() == 1)
            .take(limit)
            .map(|(_, e, _)| {
                let is_dir = e.file_type().is_dir();
                DirEntrySummary {
                    name: e.file_name().to_string_lossy().into_owned(),
                    is_dir,
                    size_bytes: if is_dir {
                        0
                    } else {
                        e.metadata().map_or(0, |m| m.len())
                    },
                }
            })
            .collect())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    fn profile(path: &Path) -> CopilotWorkspaceProfile {
        let mut p = CopilotWorkspaceProfile::new("demo");
        p.folder_paths.push(path.to_string_lossy().into_owned());
        p
    }
    #[test]
    fn all_tools_use_same_filtered_snapshot() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path();
        let idx = WorkspaceIndexer::new();
        for file in [
            ".ENV.dev.json",
            "id_rsa.txt",
            "key.pem",
            "a.key",
            "a.p12",
            "a.pfx",
            "SecretNotes.md",
            "credentials.json",
            "target/a.rs",
            "build/a.md",
            "node_modules/a.js",
            ".git/a.md",
            "dist/a.ts",
            "__pycache__/a.py",
            ".venv/a.py",
            "secrets/x.rs",
        ] {
            let path = root.join(file);
            fs::create_dir_all(path.parent().unwrap())?;
            fs::write(path, "forbidden")?;
        }
        fs::create_dir(root.join("src"))?;
        fs::write(
            root.join("src/main.rs"),
            "pub fn HTTPServer() {\n // 缓存\n}",
        )?;
        fs::write(root.join("README.md"), "# 说明\n缓存")?;
        #[cfg(unix)]
        std::os::unix::fs::symlink(root.join("SecretNotes.md"), root.join("visible.md"))?;
        let brief = idx.index(&profile(root), &[], 20);
        assert_eq!(brief.indexed_file_count, 2);
        assert!(brief.prompt_context.chars().count() <= 20);
        assert!(idx.search_workspace("forbidden", 3).is_empty());
        let hit = &idx.search_workspace("HTTPServer 缓存", 1)[0];
        assert_eq!(hit.citation, "src/main.rs:1-1");
        assert_eq!(
            idx.read_lines(&hit.chunk.absolute_path, 2, 1)?.output,
            "L2:  // 缓存"
        );
        assert!(idx.read_lines("../main.rs", 1, 3).is_err());
        assert!(idx.read_lines("..\\x", 1, 3).is_err());
        assert!(idx.read_lines("visible.md", 1, 3).is_err());
        assert!(idx.read_lines("SecretNotes.md", 1, 3).is_err());
        assert_eq!(idx.find_files("**/*.rs", None, 10)?, ["src/main.rs"]);
        assert!(idx.find_files("*", Some("../"), 10).is_err());
        assert_eq!(idx.list_dir(None, 30)?.len(), 2);
        assert_eq!(
            idx.grep("httpserver(", Some("src"), Some("*.rs"), true, true, 3)?
                .len(),
            1
        );
        assert!(idx
            .grep("forbidden", None, None, false, true, 30)?
            .is_empty());
        idx.clear();
        assert!(idx.current_brief().is_none());
        assert!(idx.read_lines("README.md", 1, 1).is_err());
        Ok(())
    }
    #[test]
    fn live_edits_and_new_files_need_no_reindex() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path();
        let idx = WorkspaceIndexer::new();
        fs::create_dir(root.join("src"))?;
        fs::write(root.join("README.md"), "# Demo\n示例说明")?;
        let path = root.join("src/main.rs");
        fs::write(&path, "beforeEdit")?;
        let brief = idx.index(&profile(root), &[], 4096);
        assert_eq!(brief.indexed_chunk_count, 0);
        assert!(brief.prompt_context.contains("示例说明") && brief.prompt_context.contains("src/"));
        assert!(!brief.prompt_context.contains("beforeEdit") && brief.prompt_context.len() < 2048);
        assert_eq!(idx.search_workspace("beforeEdit", 1).len(), 1);
        fs::write(&path, "// changed\nnewTimeout")?;
        fs::write(root.join("src/new.rs"), "newTimeout")?;
        fs::write(root.join(".env.local.rs"), "newTimeout")?;
        assert!(idx.search_workspace("beforeEdit", 1).is_empty());
        assert_eq!(idx.search_workspace("newTimeout", 5).len(), 2);
        assert_eq!(idx.grep("newTimeout", None, None, false, true, 5)?.len(), 2);
        assert_eq!(
            idx.read_lines("src/main.rs", 2, 1)?.output,
            "L2: newTimeout"
        );
        assert!(idx.read_lines(".env.local.rs", 1, 1).is_err());
        fs::remove_file(path)?;
        assert_eq!(idx.find_files("*.rs", Some("src"), 10)?, ["src/new.rs"]);
        Ok(())
    }
}
