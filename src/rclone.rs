//! High-performance `rclone` backend powered by a single persistent
//! `rclone rcd --rc-no-auth --rc-serve` daemon.
//!
//! Why a single persistent daemon instead of per-call CLI spawns:
//! - Eliminates Go process startup + OAuth2/TLS handshakes on every browse or
//!   image download (13+ concurrent workers share one warm HTTP/2 connection
//!   pool to OneDrive / Microsoft Graph).
//! - Serves both JSON-RPC (`/config/listremotes`, `/operations/list`) and
//!   direct HTTP GET + Range streaming (`/[<remote>:]/<path>`) from one
//!   localhost loopback port (bypassing any system HTTP proxy).
//! - Layers an in-memory + persistent JSON directory metadata cache
//!   (stale-while-revalidate) so revisiting or opening large OneDrive folders
//!   (1,000+ items) is instant (< 2 ms) instead of blocking on paginated
//!   Graph API calls (about 2 minutes for a 14,000-file folder).
//! - Keeps that cache fresh cheaply, on OneDrive without re-listing:
//!   - Every OneDrive listing stores a delta token taken just before it. A
//!     refresh asks the patched rclone's `changes` command what changed
//!     since (one request, ~0.5s even for 14,000 files) and applies that to
//!     the cached listing, renames and deletions included.
//!   - OneDrive also reports each folder's total size in its parent's
//!     listing, so every cached listing remembers its folder's size + mtime
//!     ("fingerprint"). A parent listing fetched anyway revalidates all its
//!     cached subfolders for free, and with stock rclone (no `changes`) a
//!     folder is only re-listed when its fingerprint changed.
//! - Asks the patched rclone (`list_minimal_fields`, see `patches/rclone`)
//!   for only the fields Kagami needs, which makes the full listings that do
//!   happen about 4x faster. Stock rclone ignores the setting.

use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

static PART_COUNTER: AtomicU64 = AtomicU64::new(1);
const STREAM_CHUNK: usize = 128 * 1024;
const DAEMON_READY_TIMEOUT: Duration = Duration::from_secs(8);
/// How long a listing is trusted without asking the remote. Past this,
/// revalidating usually costs one small request, so keep it short.
const DIR_CACHE_TTL_SECS: u64 = 60;
/// Only revalidate through a parent whose listing fits in one OneDrive page
/// (1,000 items); re-listing a bigger parent would cost more than it saves.
const PROBE_MAX_PARENT_ENTRIES: usize = 1000;
/// Makes the patched rclone `$select` only the fields Kagami needs in OneDrive
/// listings. An unknown backend option in the environment is ignored, so this
/// is harmless with stock rclone.
const MINIMAL_LISTING_ENV: &str = "RCLONE_ONEDRIVE_LIST_MINIMAL_FIELDS";
/// Keep remotes (and their folder-ID caches) alive in the daemon between
/// listings, so revisiting a folder doesn't re-resolve its path first.
const FS_CACHE_EXPIRE: &str = "1h";

/// A remote location `<remote>:<path>` with normalized forward slashes and no
/// leading slash in `path`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RcloneSpec {
    pub remote: String,
    pub path: String,
}

impl RcloneSpec {
    pub fn new(remote: impl Into<String>, path: impl Into<String>) -> Self {
        let remote = remote.into().trim_end_matches(':').to_string();
        let path = normalize_remote_path(&path.into());
        Self { remote, path }
    }

    /// Parse `remote:path/to/item` or `rclone://remote/path/to/item`.
    /// Returns `None` for ordinary local paths (including Windows drive letters).
    pub fn parse(input: &str) -> Option<Self> {
        let s = input.trim();
        if let Some(rest) = s.strip_prefix("rclone://") {
            let (remote, path) = match rest.split_once('/') {
                Some((r, p)) => (r, p),
                None => (rest, ""),
            };
            if remote.is_empty() {
                return None;
            }
            return Some(Self::new(remote, path));
        }
        if s.contains("://") {
            return None;
        }
        let (remote, path) = s.split_once(':')?;
        if remote.len() < 2
            || !remote
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
        {
            return None;
        }
        Some(Self::new(remote, path))
    }

    pub fn to_rclone_arg(&self) -> String {
        format!("{}:{}", self.remote, self.path)
    }

    pub fn virtual_path(&self) -> PathBuf {
        if self.path.is_empty() {
            PathBuf::from(format!("rclone://{}/", self.remote))
        } else {
            PathBuf::from(format!("rclone://{}/{}", self.remote, self.path))
        }
    }

    pub fn join(&self, rel: &str) -> Self {
        let rel = normalize_remote_path(rel);
        let path = if self.path.is_empty() {
            rel
        } else if rel.is_empty() {
            self.path.clone()
        } else {
            format!("{}/{}", self.path, rel)
        };
        Self::new(self.remote.clone(), path)
    }

    pub fn parent(&self) -> Option<Self> {
        if self.path.is_empty() {
            return None;
        }
        let parent = match self.path.rsplit_once('/') {
            Some((p, _)) => p.to_string(),
            None => String::new(),
        };
        Some(Self::new(self.remote.clone(), parent))
    }

    pub fn display_relative(&self, root: &Path) -> String {
        let virt = self.virtual_path();
        if let Ok(rel) = virt.strip_prefix(root) {
            let s = rel.to_string_lossy();
            if !s.is_empty() {
                return s.into_owned();
            }
        }
        self.to_rclone_arg()
    }
}

fn normalize_remote_path(p: &str) -> String {
    p.replace('\\', "/")
        .trim_matches('/')
        .split('/')
        .filter(|seg| !seg.is_empty() && *seg != ".")
        .collect::<Vec<_>>()
        .join("/")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteInfo {
    pub name: String,
    pub kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteEntry {
    #[serde(rename = "Path")]
    pub path: String,
    #[serde(rename = "Name")]
    pub name: String,
    #[serde(rename = "Size", default)]
    pub size: i64,
    #[serde(rename = "IsDir", default)]
    pub is_dir: bool,
    #[serde(rename = "ModTime", default)]
    pub mod_time: String,
    /// The backend's ID for the item. On OneDrive this is
    /// `driveID#itemID`; listings cached before IDs were kept have none.
    #[serde(rename = "ID", default, skip_serializing_if = "String::is_empty")]
    pub id: String,
}

impl RemoteEntry {
    /// The item part of `id`, lowercased: how the `changes` command names
    /// removed items.
    fn item_key(&self) -> Option<String> {
        (!self.id.is_empty()).then(|| item_key(&self.id))
    }

    pub fn known_size(&self) -> Option<u64> {
        if self.size > 0 {
            Some(self.size as u64)
        } else {
            None
        }
    }

    /// `mod_time` as seconds since 1970, if it is a valid RFC 3339 time.
    pub fn mod_time_secs(&self) -> Option<f64> {
        parse_rfc3339(&self.mod_time)
    }
}

/// What a folder looked like in its parent's listing. OneDrive reports a
/// folder's total content size there, so adding, removing or rewriting any
/// file inside it changes the fingerprint.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct DirFingerprint {
    size: i64,
    mod_time: String,
}

/// One cached directory listing, in memory and on disk (`_meta/.../*.json`).
#[derive(Debug, Clone, Serialize, Deserialize)]
struct CachedDir {
    /// When the listing was fetched.
    saved_at: u64,
    /// The folder's fingerprint taken no later than the listing, or `None`
    /// when the backend doesn't report folder sizes. Caches written before
    /// fingerprints existed load as `None`.
    #[serde(default)]
    fingerprint: Option<DirFingerprint>,
    /// Token for the remote's `changes` command, taken no later than the
    /// listing, so asking for the changes since it brings the listing up to
    /// date. `None` without the patched rclone or on other backends.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    delta_token: Option<String>,
    entries: Vec<RemoteEntry>,
}

impl CachedDir {
    /// Whether the listing can be brought up to date with `changes`: it
    /// needs a token, and IDs to match removed and renamed items by.
    fn delta_token(&self) -> Option<&str> {
        let has_ids = self.entries.iter().all(|e| !e.id.is_empty());
        self.delta_token.as_deref().filter(|_| has_ids)
    }

    fn summary(&self) -> CacheSummary {
        CacheSummary {
            len: self.entries.len(),
            saved_at: self.saved_at,
            fingerprint: self.fingerprint.clone(),
        }
    }
}

/// Everything about a cached listing except its entries (cheap to copy).
struct CacheSummary {
    len: usize,
    saved_at: u64,
    fingerprint: Option<DirFingerprint>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct CacheStats {
    pub files: usize,
    pub bytes: u64,
}

/// Runs `rclone rcd` (the arguments after the script) for as long as Kagami
/// keeps this shell's stdin open. Kagami never writes to it, so `read` returns
/// only when Kagami closes it or exits, however it exits (Quit calls `exit`
/// without running destructors, and a crash or Force Quit runs nothing), and
/// rclone is stopped then. If rclone stops by itself, so does the shell,
/// which tells `ensure_daemon_port` to start a new one.
/// (A background job's stdin is /dev/null, hence the copy on fd 3.)
const RCD_WATCHDOG: &str = r#"exec 3<&0
"$@" </dev/null 3<&- &
rclone=$!
{ read -r _ <&3; kill "$rclone"; } 2>/dev/null &
exec 3<&-
wait "$rclone""#;

/// The watchdog shell and, under it, `rclone rcd`.
struct RcdProcess {
    port: u16,
    child: Child,
}

impl Drop for RcdProcess {
    fn drop(&mut self) {
        // Closing the watchdog's stdin stops rclone, then the watchdog.
        drop(self.child.stdin.take());
        let _ = self.child.wait();
    }
}

pub struct RcloneClient {
    bin: PathBuf,
    config_path: Mutex<Option<PathBuf>>,
    cache_root: PathBuf,
    daemon: Mutex<Option<RcdProcess>>,
    dir_mem_cache: Mutex<HashMap<RcloneSpec, CachedDir>>,
    /// Remotes whose rclone has no working `changes` command (stock rclone,
    /// or a drive without folder delta feeds). Not asked again until the
    /// config changes.
    no_delta: Mutex<HashSet<String>>,
    in_flight: Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>,
}

impl RcloneClient {
    pub fn new(initial_config: Option<PathBuf>) -> Self {
        let bin = find_rclone_bin();
        let config_path = resolve_config_path(&bin, initial_config.as_deref());
        if let Some(ref p) = config_path {
            save_persisted_config_path(p);
        }
        let cache_root = default_cache_root();
        Self {
            bin,
            config_path: Mutex::new(config_path),
            cache_root,
            daemon: Mutex::new(None),
            dir_mem_cache: Mutex::new(HashMap::new()),
            no_delta: Mutex::new(HashSet::new()),
            in_flight: Mutex::new(HashMap::new()),
        }
    }

    /// A client that never looks for rclone or its config on this machine.
    #[cfg(test)]
    fn for_test(cache_root: PathBuf, config_path: Option<PathBuf>) -> Self {
        Self {
            bin: PathBuf::from("rclone-not-used-in-tests"),
            config_path: Mutex::new(config_path),
            cache_root,
            daemon: Mutex::new(None),
            dir_mem_cache: Mutex::new(HashMap::new()),
            no_delta: Mutex::new(HashSet::new()),
            in_flight: Mutex::new(HashMap::new()),
        }
    }

    pub fn config_path(&self) -> Option<PathBuf> {
        self.config_path.lock().unwrap().clone()
    }

    pub fn set_config_path(&self, path: Option<PathBuf>) {
        if let Some(ref p) = path {
            save_persisted_config_path(p);
        }
        *self.config_path.lock().unwrap() = path;
        *self.daemon.lock().unwrap() = None;
        self.dir_mem_cache.lock().unwrap().clear();
        self.no_delta.lock().unwrap().clear();
    }

    pub fn cache_root(&self) -> &Path {
        &self.cache_root
    }

    /// Ensure the single persistent `rclone rcd --rc-serve` daemon is running
    /// and return its localhost port.
    fn ensure_daemon_port(&self) -> Result<u16> {
        let mut guard = self.daemon.lock().unwrap();
        if let Some(proc_) = guard.as_mut() {
            if matches!(proc_.child.try_wait(), Ok(None)) {
                return Ok(proc_.port);
            }
            *guard = None;
        }

        let port = pick_free_port()?;
        let addr = format!("127.0.0.1:{port}");
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", RCD_WATCHDOG, "kagami-rclone"])
            .arg(&self.bin);
        if let Some(cfg) = self.config_path() {
            cmd.arg("--config").arg(cfg);
        }
        let child = cmd
            .args([
                "rcd",
                "--rc-no-auth",
                "--rc-serve",
                "--rc-addr",
                &addr,
                "--transfers",
                "8",
                "--checkers",
                "8",
                "--fs-cache-expire-duration",
                FS_CACHE_EXPIRE,
            ])
            .env(MINIMAL_LISTING_ENV, "true")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .with_context(|| format!("failed to start {} rcd", self.bin.display()))?;

        let sock_addr: SocketAddr = addr.parse().expect("valid loopback addr");
        let deadline = Instant::now() + DAEMON_READY_TIMEOUT;
        while Instant::now() < deadline {
            if TcpStream::connect_timeout(&sock_addr, Duration::from_millis(80)).is_ok() {
                *guard = Some(RcdProcess { port, child });
                return Ok(port);
            }
            std::thread::sleep(Duration::from_millis(25));
        }

        drop(RcdProcess { port, child });
        Err(anyhow!("timed out waiting for rclone rcd on {addr}"))
    }

    /// JSON-RPC POST against the persistent localhost `rclone rcd` daemon.
    fn rc_post(&self, endpoint: &str, body_json: &str) -> Result<Vec<u8>> {
        let port = self.ensure_daemon_port()?;
        let mut stream = TcpStream::connect(("127.0.0.1", port))
            .with_context(|| format!("failed to connect to rclone rcd on 127.0.0.1:{port}"))?;
        // Single-folder Graph API listings can span many pages; keep a generous
        // timeout (no spurious EAGAIN / os error 35 on large folders).
        let _ = stream.set_read_timeout(Some(Duration::from_secs(600)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));

        let req = format!(
            "POST {endpoint} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body_json}",
            body_json.len()
        );
        stream.write_all(req.as_bytes())?;
        stream.flush()?;

        let mut reader = BufReader::new(stream);
        let (status, chunked) = read_http_headers(&mut reader)?;
        let body = read_http_body(&mut reader, chunked)?;
        if status >= 400 {
            let msg = String::from_utf8_lossy(&body);
            return Err(anyhow!(
                "rclone rc {endpoint} HTTP {status}: {}",
                msg.trim()
            ));
        }
        Ok(body)
    }

    /// List configured remotes and their types (fast: reads section types from
    /// `rclone.conf` + `/config/listremotes`, never touching tokens/secrets).
    pub fn list_remotes(&self) -> Result<Vec<RemoteInfo>> {
        let body = self.rc_post("/config/listremotes", "{}")?;
        #[derive(Deserialize)]
        struct ListRemotesResp {
            #[serde(default)]
            remotes: Vec<String>,
        }
        let parsed: ListRemotesResp =
            serde_json::from_slice(&body).context("failed to parse listremotes response")?;
        let types = self
            .config_path()
            .map(|p| read_remote_types_from_conf(&p))
            .unwrap_or_default();
        Ok(parsed
            .remotes
            .into_iter()
            .map(|name| {
                let kind = types
                    .get(&name)
                    .cloned()
                    .unwrap_or_else(|| "remote".to_string());
                RemoteInfo { name, kind }
            })
            .collect())
    }

    /// Run `f` on `spec`'s cached listing, loading it from disk into memory
    /// on first use. Never touches the network.
    fn with_cached<R>(&self, spec: &RcloneSpec, f: impl FnOnce(&CachedDir) -> R) -> Option<R> {
        if let Some(c) = self.dir_mem_cache.lock().unwrap().get(spec) {
            return Some(f(c));
        }
        let bytes = std::fs::read(self.dir_meta_path(spec)).ok()?;
        let disk: CachedDir = serde_json::from_slice(&bytes).ok()?;
        let mut mem = self.dir_mem_cache.lock().unwrap();
        Some(f(mem.entry(spec.clone()).or_insert(disk)))
    }

    /// Return cached directory entries immediately if available (memory or disk),
    /// alongside whether the cache entry is still fresh.
    pub fn cached_dir(&self, spec: &RcloneSpec) -> Option<(Vec<RemoteEntry>, bool)> {
        let (entries, summary) = self.with_cached(spec, |c| (c.entries.clone(), c.summary()))?;
        Some((entries, self.is_fresh(spec, &summary)))
    }

    fn is_fresh(&self, spec: &RcloneSpec, summary: &CacheSummary) -> bool {
        let verified = self.verified_at(spec, summary.saved_at, summary.fingerprint.as_ref());
        unix_now().saturating_sub(verified) < DIR_CACHE_TTL_SECS
    }

    /// The latest time `spec`'s cached listing is known to have been current:
    /// when it was fetched, or when its parent was last listed if the parent
    /// still showed the same fingerprint. This is how one parent listing
    /// revalidates all of its cached subfolders without any extra requests.
    fn verified_at(&self, spec: &RcloneSpec, saved_at: u64, fp: Option<&DirFingerprint>) -> u64 {
        let (Some(fp), Some(parent), Some(name)) = (fp, spec.parent(), leaf_name(spec)) else {
            return saved_at;
        };
        let parent_saw_same = self
            .with_cached(&parent, |p| {
                (find_dir_fingerprint(&p.entries, name).as_ref() == Some(fp)).then_some(p.saved_at)
            })
            .flatten();
        parent_saw_same.map_or(saved_at, |t| t.max(saved_at))
    }

    /// `spec`'s fingerprint as recorded in its parent's cached listing.
    /// Never touches the network.
    fn fingerprint_from_parent_cache(&self, spec: &RcloneSpec) -> Option<DirFingerprint> {
        let parent = spec.parent()?;
        let name = leaf_name(spec)?;
        self.with_cached(&parent, |p| find_dir_fingerprint(&p.entries, name))
            .flatten()
    }

    /// `spec`'s fingerprint as the remote reports it now. Re-lists the parent
    /// first unless that listing is fresh and `force` is unset. `None` when
    /// the backend doesn't report folder sizes, or the parent isn't cached or
    /// is too big to re-list cheaply.
    fn current_fingerprint(&self, spec: &RcloneSpec, force: bool) -> Option<DirFingerprint> {
        if !self.is_onedrive(&spec.remote) {
            return None;
        }
        let parent = spec.parent()?;
        let summary = self.with_cached(&parent, CachedDir::summary)?;
        if force || !self.is_fresh(&parent, &summary) {
            if summary.len > PROBE_MAX_PARENT_ENTRIES {
                return None;
            }
            self.list_dir_live(&parent).ok()?;
        }
        self.fingerprint_from_parent_cache(spec)
    }

    /// Only OneDrive is known to report a folder's total content size (which
    /// changes whenever anything inside does), and only it has the patched
    /// `changes` command. Other backends report -1, or a size that ignores
    /// the folder's contents, so they always get a full re-list.
    fn is_onedrive(&self, remote: &str) -> bool {
        self.config_path()
            .map(|p| read_remote_types_from_conf(&p))
            .and_then(|types| types.get(remote).cloned())
            .is_some_and(|kind| kind == "onedrive")
    }

    fn save_dir_cache(
        &self,
        spec: &RcloneSpec,
        entries: &[RemoteEntry],
        fingerprint: Option<DirFingerprint>,
        delta_token: Option<String>,
    ) {
        let cached = CachedDir {
            saved_at: unix_now(),
            fingerprint,
            delta_token,
            entries: entries.to_vec(),
        };
        let meta_path = self.dir_meta_path(spec);
        if let Some(parent) = meta_path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_vec(&cached) {
            let _ = std::fs::write(meta_path, json);
        }
        self.dir_mem_cache
            .lock()
            .unwrap()
            .insert(spec.clone(), cached);
    }

    fn dir_meta_path(&self, spec: &RcloneSpec) -> PathBuf {
        let mut p = self
            .cache_root
            .join("_meta")
            .join(sanitize_segment(&spec.remote));
        if spec.path.is_empty() {
            p.push("_root.json");
        } else {
            for seg in spec.path.split('/').filter(|s| !s.is_empty()) {
                p.push(sanitize_segment(seg));
            }
            p.push("_dir.json");
        }
        p
    }

    /// Fetch live immediate children of `spec` via persistent `rclone rcd` and
    /// update the in-memory + disk metadata cache.
    pub fn list_dir_live(&self, spec: &RcloneSpec) -> Result<Vec<RemoteEntry>> {
        // Both taken before listing, so they are never newer than the
        // listing: a change made in between is seen again next time
        // (applying it twice is harmless), never missed.
        let fingerprint = self.fingerprint_from_parent_cache(spec);
        let delta_token = self.start_delta(spec);
        let payload = serde_json::json!({
            "fs": format!("{}:", spec.remote),
            "remote": spec.path,
            "opt": {
                "noMimeType": true,
            }
        })
        .to_string();
        let body = self.rc_post("/operations/list", &payload)?;
        let entries = parse_rc_list(&body)?;
        self.save_dir_cache(spec, &entries, fingerprint, delta_token);
        Ok(entries)
    }

    /// Whether to try the `changes` command on `remote`.
    fn delta_usable(&self, remote: &str) -> bool {
        self.is_onedrive(remote) && !self.no_delta.lock().unwrap().contains(remote)
    }

    /// A token for `changes` on `spec` as of now, or `None` when the remote
    /// has no working `changes` command (then it isn't asked again).
    fn start_delta(&self, spec: &RcloneSpec) -> Option<String> {
        if !self.delta_usable(&spec.remote) {
            return None;
        }
        match self.rc_changes(spec, None) {
            Ok(Changes { token: Some(t), .. }) => Some(t),
            _ => {
                self.no_delta.lock().unwrap().insert(spec.remote.clone());
                None
            }
        }
    }

    /// Run the patched rclone's `changes` command on `spec` through the
    /// daemon: a new token when `token` is `None`, otherwise what changed
    /// since `token`.
    fn rc_changes(&self, spec: &RcloneSpec, token: Option<&str>) -> Result<Changes> {
        let mut opt = serde_json::Map::new();
        if let Some(t) = token {
            opt.insert("token".into(), t.into());
        }
        let payload = serde_json::json!({
            "command": "changes",
            "fs": format!("{}:", spec.remote),
            "arg": [spec.path],
            "opt": opt,
        })
        .to_string();
        let body = self.rc_post("/backend/command", &payload)?;
        #[derive(Deserialize)]
        struct Resp {
            result: Changes,
        }
        let resp: Resp =
            serde_json::from_slice(&body).context("failed to parse rclone changes response")?;
        Ok(resp.result)
    }

    /// Bring `spec`'s cached listing up to date from its delta feed. `None`
    /// when that isn't possible (no token, stock rclone, the token expired,
    /// or the request failed): the caller then falls back to listing.
    fn refresh_by_delta(&self, spec: &RcloneSpec) -> Option<Option<Vec<RemoteEntry>>> {
        if !self.delta_usable(&spec.remote) {
            return None;
        }
        let token = self
            .with_cached(spec, |c| c.delta_token().map(str::to_owned))
            .flatten()?;
        let changes = self.rc_changes(spec, Some(&token)).ok()?;
        let new_token = changes.token.clone().filter(|_| !changes.reset)?;
        let mut entries = self.with_cached(spec, |c| c.entries.clone())?;
        let changed = apply_changes(&mut entries, changes);
        // A parent listing is never newer than this, so its view of the
        // folder is safe to keep as the fingerprint.
        let fingerprint = self.fingerprint_from_parent_cache(spec);
        self.save_dir_cache(spec, &entries, fingerprint, Some(new_token));
        Some(changed.then_some(entries))
    }

    /// Bring `spec`'s cached listing up to date as cheaply as possible.
    ///
    /// On OneDrive with the patched rclone this is one request for the
    /// changes since the listing, whatever the folder's size. Otherwise it
    /// is usually one small request: re-list the parent (skipped when that
    /// listing is fresh, unless `force`) and compare `spec`'s fingerprint
    /// there with the cached one. Only when it changed, or can't be checked,
    /// is `spec` itself re-listed. Returns `None` when the cached listing is
    /// still current, otherwise the fresh entries.
    pub fn refresh_dir(&self, spec: &RcloneSpec, force: bool) -> Result<Option<Vec<RemoteEntry>>> {
        if let Some(result) = self.refresh_by_delta(spec) {
            return Ok(result);
        }
        let cached = self.with_cached(spec, |c| c.fingerprint.clone()).flatten();
        // Ask even when there's nothing cached to compare with: the parent
        // listing it refreshes gives the full listing below a current
        // fingerprint to store.
        let current = self.current_fingerprint(spec, force);
        if cached.is_some() && cached == current {
            return Ok(None);
        }
        self.list_dir_live(spec).map(Some)
    }

    /// Return cached directory entries if present, otherwise fetch live and
    /// cache. A stale cached listing is still returned (instant) unless its
    /// parent's fresh listing shows the folder has changed since, which
    /// costs no request to find out; then it is refreshed.
    pub fn list_dir_fast(&self, spec: &RcloneSpec) -> Result<Vec<RemoteEntry>> {
        if let Some((entries, fresh)) = self.cached_dir(spec) {
            let known_changed = !fresh
                && spec.parent().is_some_and(|parent| {
                    self.is_onedrive(&spec.remote)
                        && self
                            .with_cached(&parent, CachedDir::summary)
                            .is_some_and(|s| self.is_fresh(&parent, &s))
                });
            if !known_changed {
                return Ok(entries);
            }
            return Ok(self.refresh_dir(spec, false)?.unwrap_or(entries));
        }
        self.list_dir_live(spec)
    }

    pub fn cache_path(&self, spec: &RcloneSpec) -> PathBuf {
        let mut p = self.cache_root.join(sanitize_segment(&spec.remote));
        for seg in spec.path.split('/').filter(|s| !s.is_empty()) {
            if seg == ".." {
                p.push("_");
            } else {
                p.push(seg);
            }
        }
        p
    }

    pub fn cached_file(&self, spec: &RcloneSpec, expected_size: Option<u64>) -> Option<PathBuf> {
        let path = self.cache_path(spec);
        let meta = std::fs::metadata(&path).ok()?;
        if !meta.is_file() {
            return None;
        }
        let len = meta.len();
        if let Some(exp) = expected_size {
            if len == exp {
                return Some(path);
            }
            return None;
        }
        if len > 0 { Some(path) } else { None }
    }

    /// Ensure `spec` is cached locally, streaming over localhost HTTP from the
    /// persistent `rclone rcd --rc-serve` daemon (zero subprocess spawning).
    /// Concurrent callers for the same file share one download.
    pub fn ensure_cached(
        &self,
        spec: &RcloneSpec,
        expected_size: Option<u64>,
        cancelled: &dyn Fn() -> bool,
    ) -> Option<PathBuf> {
        if let Some(p) = self.cached_file(spec, expected_size) {
            return Some(p);
        }
        if cancelled() {
            return None;
        }

        let target = self.cache_path(spec);
        let lock = {
            let mut map = self.in_flight.lock().unwrap();
            map.entry(target.clone())
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .clone()
        };

        let _guard = lock.lock().unwrap();

        if let Some(p) = self.cached_file(spec, expected_size) {
            return Some(p);
        }
        if cancelled() {
            return None;
        }

        let result = self.download_via_rcd(spec, &target, expected_size, cancelled);

        if let Ok(mut map) = self.in_flight.lock()
            && let Some(entry) = map.get(&target)
            && Arc::strong_count(entry) <= 2
        {
            map.remove(&target);
        }

        result
    }

    fn download_via_rcd(
        &self,
        spec: &RcloneSpec,
        target: &Path,
        expected_size: Option<u64>,
        cancelled: &dyn Fn() -> bool,
    ) -> Option<PathBuf> {
        let port = self.ensure_daemon_port().ok()?;
        let parent = target.parent()?;
        std::fs::create_dir_all(parent).ok()?;

        let seq = PART_COUNTER.fetch_add(1, Ordering::Relaxed);
        let file_name = target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("file");
        let part = parent.join(format!(".{file_name}.part.{}.{seq}", std::process::id()));

        let mut stream = TcpStream::connect(("127.0.0.1", port)).ok()?;
        let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(15)));

        let encoded = percent_encode_path(&spec.path);
        let req = format!(
            "GET /[{}:]/{encoded} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n",
            spec.remote
        );
        if stream.write_all(req.as_bytes()).is_err() || stream.flush().is_err() {
            return None;
        }

        let mut reader = BufReader::new(stream);
        let (status, chunked) = read_http_headers(&mut reader).ok()?;
        if status >= 400 {
            return None;
        }

        let mut out_file = std::fs::File::create(&part).ok()?;
        let total = stream_http_body_to_file(&mut reader, chunked, &mut out_file, cancelled);
        drop(out_file);

        let Some(total) = total else {
            let _ = std::fs::remove_file(&part);
            return None;
        };
        if let Some(exp) = expected_size
            && total != exp
        {
            let _ = std::fs::remove_file(&part);
            return None;
        }

        if std::fs::rename(&part, target).is_err() {
            let _ = std::fs::remove_file(&part);
            return None;
        }
        Some(target.to_path_buf())
    }

    pub fn read_bytes(
        &self,
        spec: &RcloneSpec,
        expected_size: Option<u64>,
        cancelled: &dyn Fn() -> bool,
    ) -> Option<Vec<u8>> {
        let local = self.ensure_cached(spec, expected_size, cancelled)?;
        if cancelled() {
            return None;
        }
        std::fs::read(local).ok()
    }

    /// Return a localhost HTTP URL that streams `spec` directly from the
    /// persistent `rclone rcd --rc-serve` daemon (supports HTTP Range seeking).
    pub fn video_url(&self, spec: &RcloneSpec) -> Result<String> {
        let port = self.ensure_daemon_port()?;
        let encoded = percent_encode_path(&spec.path);
        Ok(format!(
            "http://127.0.0.1:{port}/[{}:]/{encoded}",
            spec.remote
        ))
    }

    pub fn cache_stats(&self) -> CacheStats {
        let mut stats = CacheStats::default();
        walk_cache_stats(&self.cache_root, &mut stats);
        stats
    }

    /// Delete every downloaded file. Folder listings (`_meta`) are kept:
    /// they are small, and re-listing a big OneDrive folder from scratch
    /// takes tens of seconds.
    pub fn clear_cache(&self) -> Result<()> {
        let Ok(entries) = std::fs::read_dir(&self.cache_root) else {
            return Ok(());
        };
        for entry in entries.flatten() {
            if entry.file_name() == "_meta" {
                continue;
            }
            let p = entry.path();
            let res = if entry.file_type().is_ok_and(|t| t.is_dir()) {
                std::fs::remove_dir_all(&p)
            } else {
                std::fs::remove_file(&p)
            };
            res.with_context(|| format!("failed to remove {}", p.display()))?;
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Minimal zero-dependency HTTP/1.1 loopback reader
// ---------------------------------------------------------------------------

fn read_http_headers(reader: &mut BufReader<TcpStream>) -> Result<(u16, bool)> {
    let mut status_line = String::new();
    let n = reader.read_line(&mut status_line)?;
    if n == 0 {
        return Err(anyhow!("empty HTTP response from rclone rcd"));
    }
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| anyhow!("invalid HTTP status line: {}", status_line.trim()))?;

    let mut chunked = false;
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line)?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':')
            && k.trim().eq_ignore_ascii_case("transfer-encoding")
            && v.to_ascii_lowercase().contains("chunked")
        {
            chunked = true;
        }
    }
    Ok((status, chunked))
}

fn read_http_body(reader: &mut BufReader<TcpStream>, chunked: bool) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    if !chunked {
        reader.read_to_end(&mut out)?;
        return Ok(out);
    }
    loop {
        let mut size_line = String::new();
        if reader.read_line(&mut size_line)? == 0 {
            break;
        }
        let hex = size_line.trim().split(';').next().unwrap_or("");
        let len =
            usize::from_str_radix(hex, 16).with_context(|| format!("bad chunk size: {hex}"))?;
        if len == 0 {
            break;
        }
        let start = out.len();
        out.resize(start + len, 0);
        reader.read_exact(&mut out[start..start + len])?;
        let mut crlf = [0u8; 2];
        let _ = reader.read_exact(&mut crlf);
    }
    Ok(out)
}

fn stream_http_body_to_file(
    reader: &mut BufReader<TcpStream>,
    chunked: bool,
    out: &mut std::fs::File,
    cancelled: &dyn Fn() -> bool,
) -> Option<u64> {
    let mut buf = vec![0u8; STREAM_CHUNK];
    let mut total: u64 = 0;

    if !chunked {
        loop {
            if cancelled() {
                return None;
            }
            match reader.read(&mut buf) {
                Ok(0) => return Some(total),
                Ok(n) => {
                    out.write_all(&buf[..n]).ok()?;
                    total += n as u64;
                }
                Err(_) => return None,
            }
        }
    }

    loop {
        if cancelled() {
            return None;
        }
        let mut size_line = String::new();
        if reader.read_line(&mut size_line).ok()? == 0 {
            return Some(total);
        }
        let hex = size_line.trim().split(';').next().unwrap_or("");
        let mut remaining = usize::from_str_radix(hex, 16).ok()?;
        if remaining == 0 {
            return Some(total);
        }
        while remaining > 0 {
            if cancelled() {
                return None;
            }
            let want = remaining.min(buf.len());
            let n = reader.read(&mut buf[..want]).ok()?;
            if n == 0 {
                return None;
            }
            out.write_all(&buf[..n]).ok()?;
            total += n as u64;
            remaining -= n;
        }
        let mut crlf = [0u8; 2];
        let _ = reader.read_exact(&mut crlf);
    }
}

fn parse_rc_list(bytes: &[u8]) -> Result<Vec<RemoteEntry>> {
    #[derive(Deserialize)]
    struct ListResp {
        #[serde(default)]
        list: Vec<RemoteEntry>,
    }
    let resp: ListResp =
        serde_json::from_slice(bytes).context("failed to parse rclone rc list response")?;
    Ok(resp.list)
}

/// The result of the patched rclone's `changes` backend command.
#[derive(Debug, Default, Deserialize)]
struct Changes {
    #[serde(default)]
    token: Option<String>,
    /// The token expired: list the folder again.
    #[serde(default)]
    reset: bool,
    /// Direct children added or changed since the token.
    #[serde(default)]
    items: Vec<RemoteEntry>,
    /// Item IDs (without any `driveID#`) that are no longer direct
    /// children, or never were (changes further down the tree).
    #[serde(default)]
    removed: Vec<String>,
}

/// The item part of a `driveID#itemID` ID, lowercased.
fn item_key(id: &str) -> String {
    id.rsplit('#').next().unwrap_or(id).to_ascii_lowercase()
}

/// Apply `changes` to a listing: drop removed items, replace changed ones in
/// place (by ID, so a rename keeps its position) and append new ones.
/// Returns whether the listing changed.
fn apply_changes(entries: &mut Vec<RemoteEntry>, changes: Changes) -> bool {
    let removed: HashSet<String> = changes.removed.iter().map(|id| item_key(id)).collect();
    let mut updates: HashMap<String, RemoteEntry> = HashMap::new();
    let mut new_order = Vec::new();
    for item in changes.items {
        let Some(key) = item.item_key() else { continue };
        if updates.insert(key.clone(), item).is_none() {
            new_order.push(key);
        }
    }
    let before = entries.len();
    let mut changed = false;
    entries.retain_mut(|e| {
        let Some(key) = e.item_key() else { return true };
        if let Some(item) = updates.remove(&key) {
            changed |= item.name != e.name
                || item.size != e.size
                || item.mod_time != e.mod_time
                || item.is_dir != e.is_dir;
            *e = item;
            true
        } else {
            !removed.contains(&key)
        }
    });
    changed |= entries.len() != before;
    for key in new_order {
        if let Some(item) = updates.remove(&key) {
            entries.push(item);
            changed = true;
        }
    }
    changed
}

/// Seconds since 1970 for an RFC 3339 time such as `2026-02-16T06:56:51Z`
/// or `2026-02-16T07:56:51.123+01:00` (what rclone reports as `ModTime`).
fn parse_rfc3339(s: &str) -> Option<f64> {
    let b = s.as_bytes();
    let num = |from: usize, len: usize| -> Option<i64> {
        let digits = s.get(from..from + len)?;
        digits
            .bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| digits.parse().ok())?
    };
    if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || !matches!(b[10], b'T' | b't' | b' ') {
        return None;
    }
    let (year, month, day) = (num(0, 4)?, num(5, 2)?, num(8, 2)?);
    let (hour, minute, second) = (num(11, 2)?, num(14, 2)?, num(17, 2)?);
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) || hour > 23 || minute > 59 {
        return None;
    }
    let mut i = 19;
    let mut fraction = 0.0;
    if b.get(i) == Some(&b'.') {
        let start = i;
        i += 1;
        while b.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
        fraction = format!("0{}", &s[start..i]).parse().ok()?;
    }
    let offset = match *b.get(i)? {
        b'Z' | b'z' if i + 1 == b.len() => 0,
        sign @ (b'+' | b'-') if i + 6 == b.len() && b[i + 3] == b':' => {
            let secs = num(i + 1, 2)? * 3600 + num(i + 4, 2)? * 60;
            if sign == b'+' { secs } else { -secs }
        }
        _ => return None,
    };
    // Days since 1970-01-01 in the proleptic Gregorian calendar (Howard
    // Hinnant's days_from_civil).
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let secs = days * 86_400 + hour * 3600 + minute * 60 + second - offset;
    Some(secs as f64 + fraction)
}

/// The last path segment of `spec`, i.e. its name in its parent's listing.
fn leaf_name(spec: &RcloneSpec) -> Option<&str> {
    spec.path.rsplit('/').next().filter(|s| !s.is_empty())
}

/// The fingerprint of folder `name` in a listing, if the backend reported a
/// size for it (folders without one come back as -1).
fn find_dir_fingerprint(entries: &[RemoteEntry], name: &str) -> Option<DirFingerprint> {
    entries
        .iter()
        .find(|e| e.is_dir && e.name == name && e.size >= 0)
        .map(|e| DirFingerprint {
            size: e.size,
            mod_time: e.mod_time.clone(),
        })
}

/// Read only `[section]` names and `type = ...` lines from `rclone.conf` so we
/// can show backend types (e.g. `onedrive`, `dropbox`) without reading tokens.
fn read_remote_types_from_conf(path: &Path) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let Ok(text) = std::fs::read_to_string(path) else {
        return map;
    };
    let mut current: Option<String> = None;
    for line in text.lines() {
        let t = line.trim();
        if let Some(sec) = t.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            current = Some(sec.trim().to_string());
        } else if let Some((k, v)) = t.split_once('=')
            && k.trim().eq_ignore_ascii_case("type")
            && let Some(ref sec) = current
        {
            map.insert(sec.clone(), v.trim().to_string());
        }
    }
    map
}

fn walk_cache_stats(dir: &Path, stats: &mut CacheStats) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(ft) = entry.file_type() else { continue };
        let name = entry.file_name();
        if name == "_meta" {
            continue; // exclude tiny directory metadata cache from media cache count
        }
        let p = entry.path();
        if ft.is_dir() {
            walk_cache_stats(&p, stats);
        } else if ft.is_file() {
            stats.files += 1;
            if let Ok(m) = entry.metadata() {
                stats.bytes += m.len();
            }
        }
    }
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn find_rclone_bin() -> PathBuf {
    if let Some(p) = std::env::var_os("KAGAMI_RCLONE_BIN") {
        let pb = PathBuf::from(p);
        if pb.exists() {
            return pb;
        }
    }
    // The patched rclone bundled next to the executable
    // (Kagami.app/Contents/MacOS/rclone), see scripts/build-rclone.sh.
    if let Some(p) = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join("rclone")))
        .filter(|p| p.is_file())
    {
        return p;
    }
    if let Some(p) = which_in_path("rclone") {
        return p;
    }
    for candidate in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"] {
        let p = PathBuf::from(candidate);
        if p.exists() {
            return p;
        }
    }
    PathBuf::from("rclone")
}

fn which_in_path(name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

pub fn has_configured_rclone(explicit: Option<&Path>) -> bool {
    let bin = find_rclone_bin();
    resolve_config_path(&bin, explicit).is_some()
}

fn persisted_config_file() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").map(PathBuf::from)?;
    #[cfg(target_os = "macos")]
    {
        Some(home.join("Library/Application Support/Kagami/rclone_config.txt"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Some(home.join(".config/kagami/rclone_config.txt"))
    }
}

fn load_persisted_config_path() -> Option<PathBuf> {
    let file = persisted_config_file()?;
    let text = std::fs::read_to_string(file).ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    let p = PathBuf::from(trimmed);
    p.exists().then_some(p)
}

fn save_persisted_config_path(path: &Path) {
    if let Some(file) = persisted_config_file() {
        if let Some(parent) = file.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let _ = std::fs::write(file, path.to_string_lossy().as_bytes());
    }
}

fn resolve_config_path(bin: &Path, saved: Option<&Path>) -> Option<PathBuf> {
    if let Some(p) = saved
        && p.exists()
    {
        return Some(p.to_path_buf());
    }
    for var in ["KAGAMI_RCLONE_CONFIG", "RCLONE_CONFIG"] {
        if let Some(v) = std::env::var_os(var) {
            let p = PathBuf::from(v);
            if p.exists() {
                return Some(p);
            }
        }
    }
    if let Some(p) = load_persisted_config_path() {
        return Some(p);
    }
    let out = Command::new(bin).args(["config", "file"]).output().ok()?;
    if out.status.success() {
        let text = String::from_utf8_lossy(&out.stdout);
        for line in text.lines().rev() {
            let trimmed = line.trim();
            if !trimmed.is_empty() && !trimmed.starts_with("Configuration file") {
                let p = PathBuf::from(trimmed);
                if p.exists() {
                    return Some(p);
                }
            }
        }
    }
    None
}

fn default_cache_root() -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            return home.join("Library/Caches/Kagami/rclone");
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        if let Some(xdg) = std::env::var_os("XDG_CACHE_HOME").map(PathBuf::from) {
            return xdg.join("kagami/rclone");
        }
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            return home.join(".cache/kagami/rclone");
        }
    }
    std::env::temp_dir().join("kagami-rclone-cache")
}

fn sanitize_segment(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn pick_free_port() -> Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0").context("failed to bind ephemeral port")?;
    Ok(listener.local_addr()?.port())
}

pub fn percent_encode_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for byte in path.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => {
                out.push(byte as char);
            }
            b => {
                out.push('%');
                out.push_str(&format!("{b:02X}"));
            }
        }
    }
    out
}

// Only the egui browser (not macOS) shows sizes from Rust.
#[cfg_attr(target_os = "macos", allow(dead_code))]
pub fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * KB;
    const GB: f64 = 1024.0 * MB;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.0} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_remote_specs_and_rejects_local_paths() {
        assert_eq!(
            RcloneSpec::parse("onedrive:Pixiv/sub"),
            Some(RcloneSpec {
                remote: "onedrive".into(),
                path: "Pixiv/sub".into()
            })
        );
        assert_eq!(
            RcloneSpec::parse("rclone://onedrive/Pixiv/a.jpg"),
            Some(RcloneSpec {
                remote: "onedrive".into(),
                path: "Pixiv/a.jpg".into()
            })
        );
        assert_eq!(
            RcloneSpec::parse("onedrive:"),
            Some(RcloneSpec {
                remote: "onedrive".into(),
                path: "".into()
            })
        );
        assert_eq!(RcloneSpec::parse("/Users/me/Photos"), None);
        assert_eq!(RcloneSpec::parse("C:\\Users\\me\\Photos"), None);
        assert_eq!(RcloneSpec::parse("https://example.com/a.jpg"), None);
    }

    #[test]
    fn join_parent_and_relative_display() {
        let root = RcloneSpec::parse("onedrive:Pixiv").unwrap();
        let child = root.join("artist/01.jpg");
        assert_eq!(child.to_rclone_arg(), "onedrive:Pixiv/artist/01.jpg");
        assert_eq!(
            child.display_relative(&root.virtual_path()),
            "artist/01.jpg"
        );
        assert_eq!(
            child.parent().unwrap().to_rclone_arg(),
            "onedrive:Pixiv/artist"
        );
        assert_eq!(root.parent().unwrap().to_rclone_arg(), "onedrive:");
        assert_eq!(root.parent().unwrap().parent(), None);
    }

    #[test]
    fn percent_encodes_spaces_and_unicode() {
        assert_eq!(
            percent_encode_path("Pixiv/foo bar/日本語.jpg"),
            "Pixiv/foo%20bar/%E6%97%A5%E6%9C%AC%E8%AA%9E.jpg"
        );
    }

    #[test]
    fn parses_rc_list_response() {
        let json = br#"{"list":[
            {"Path":"a/b.jpg","Name":"b.jpg","Size":12345,"IsDir":false,"ModTime":"2026-01-01T12:30:00Z"},
            {"Path":"sub","Name":"sub","Size":-1,"IsDir":true}
        ]}"#;
        let entries = parse_rc_list(json).unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].known_size(), Some(12345));
        assert!(entries[0].mod_time_secs().is_some());
        assert!(entries[1].is_dir);
        assert_eq!(entries[1].known_size(), None);
    }

    fn dir(name: &str, size: i64) -> RemoteEntry {
        RemoteEntry {
            path: name.into(),
            name: name.into(),
            size,
            is_dir: true,
            mod_time: "2026-02-16T06:56:51Z".into(),
            id: format!("drive#drive!{name}"),
        }
    }

    fn file(name: &str) -> RemoteEntry {
        RemoteEntry {
            path: name.into(),
            name: name.into(),
            size: 10,
            is_dir: false,
            mod_time: "2026-02-16T06:56:51Z".into(),
            id: format!("drive#drive!{name}"),
        }
    }

    /// A client over a fresh temp cache with one OneDrive remote `od` that
    /// has `od:Pixiv` (listing `artist` at `artist_size`) and
    /// `od:Pixiv/artist` cached, both fetched `age` seconds ago.
    fn cached_client(tag: &str, artist_size: i64, age: u64) -> (RcloneClient, RcloneSpec) {
        let root =
            std::env::temp_dir().join(format!("kagami-rclone-test-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let conf = root.join("rclone.conf");
        std::fs::write(&conf, "[od]\ntype = onedrive\ntoken = secret\n").unwrap();
        let client = RcloneClient::for_test(root.join("cache"), Some(conf));

        let parent = RcloneSpec::new("od", "Pixiv");
        let artist = parent.join("artist");
        client.save_dir_cache(&parent, &[dir("artist", artist_size)], None, None);
        let fp = client.fingerprint_from_parent_cache(&artist);
        client.save_dir_cache(&artist, &[file("1.jpg")], fp, None);
        let mut mem = client.dir_mem_cache.lock().unwrap();
        for c in mem.values_mut() {
            c.saved_at -= age;
        }
        drop(mem);
        (client, artist)
    }

    #[test]
    fn listing_records_fingerprint_from_parent() {
        let (client, artist) = cached_client("record", 500, 0);
        let fp = client
            .with_cached(&artist, |c| c.fingerprint.clone())
            .flatten();
        assert_eq!(fp.map(|f| f.size), Some(500));
    }

    #[test]
    fn fresh_parent_with_same_fingerprint_revalidates_child() {
        let (client, artist) = cached_client("same", 500, 3600);
        assert!(!client.cached_dir(&artist).unwrap().1, "both an hour old");
        // The parent gets re-listed and still shows the same size.
        let parent = artist.parent().unwrap();
        client.save_dir_cache(&parent, &[dir("artist", 500)], None, None);
        assert!(client.cached_dir(&artist).unwrap().1);
        // ...so refreshing needs no listing of the child (or any request:
        // the parent is fresh and the client has no rclone to call).
        assert!(client.refresh_dir(&artist, false).unwrap().is_none());
    }

    #[test]
    fn fresh_parent_with_new_size_marks_child_stale() {
        let (client, artist) = cached_client("changed", 500, 3600);
        let parent = artist.parent().unwrap();
        client.save_dir_cache(&parent, &[dir("artist", 777)], None, None);
        assert!(!client.cached_dir(&artist).unwrap().1);
    }

    #[test]
    fn folders_without_sizes_get_no_fingerprint() {
        let (client, artist) = cached_client("nosize", -1, 0);
        let fp = client
            .with_cached(&artist, |c| c.fingerprint.clone())
            .flatten();
        assert_eq!(fp, None);
    }

    #[test]
    fn loads_caches_written_before_fingerprints() {
        let (client, artist) = cached_client("legacy", 500, 0);
        std::fs::write(
            client.dir_meta_path(&artist),
            br#"{"saved_at":1,"entries":[{"Path":"a.jpg","Name":"a.jpg","Size":3,"IsDir":false}]}"#,
        )
        .unwrap();
        client.dir_mem_cache.lock().unwrap().clear();
        let (entries, fresh) = client.cached_dir(&artist).unwrap();
        assert_eq!(entries.len(), 1);
        assert!(!fresh);
    }

    fn names(entries: &[RemoteEntry]) -> Vec<&str> {
        entries.iter().map(|e| e.name.as_str()).collect()
    }

    #[test]
    fn parses_changes_and_applies_them_by_id() {
        // Shaped like the patched rclone's output for: a.txt renamed to
        // a2.txt, c.txt added, b.txt deleted, sub/d.txt added.
        let json = br#"{"result": {"token": "t2",
            "items": [
              {"Path":"x/a2.txt","Name":"a2.txt","Size":2,"ModTime":"2026-12-28T23:43:00Z","IsDir":false,"ID":"DRIVE#DRIVE!A"},
              {"Path":"x/c.txt","Name":"c.txt","Size":4,"ModTime":"2026-12-28T23:43:00Z","IsDir":false,"ID":"DRIVE#DRIVE!C"},
              {"Path":"x/sub","Name":"sub","Size":5,"ModTime":"2026-12-28T23:43:00Z","IsDir":true,"ID":"DRIVE#DRIVE!SUB"}],
            "removed": ["drive!b", "drive!d"]}}"#;
        #[derive(Deserialize)]
        struct Resp {
            result: Changes,
        }
        let changes = serde_json::from_slice::<Resp>(json).unwrap().result;
        assert_eq!(changes.token.as_deref(), Some("t2"));
        assert!(!changes.reset);

        let mut entries = vec![file("a"), file("b"), dir("sub", 0)];
        for e in &mut entries {
            e.id = e.id.to_ascii_uppercase();
        }
        assert!(apply_changes(&mut entries, changes));
        assert_eq!(names(&entries), ["a2.txt", "sub", "c.txt"]);
        assert_eq!(entries[1].size, 5);
    }

    #[test]
    fn changes_outside_the_listing_change_nothing() {
        let mut entries = vec![file("a"), dir("sub", 7)];
        let changes = Changes {
            token: Some("t".into()),
            items: vec![file("a")],
            removed: vec!["drive!deep-in-sub".into()],
            ..Default::default()
        };
        assert!(!apply_changes(&mut entries, changes));
        assert_eq!(names(&entries), ["a", "sub"]);
    }

    #[test]
    fn listings_without_ids_are_not_refreshed_by_delta() {
        let with_ids = CachedDir {
            saved_at: 0,
            fingerprint: None,
            delta_token: Some("t".into()),
            entries: vec![file("a")],
        };
        assert_eq!(with_ids.delta_token(), Some("t"));
        let mut legacy = with_ids.clone();
        legacy.entries[0].id.clear();
        assert_eq!(legacy.delta_token(), None);
    }

    #[test]
    fn parses_rfc3339_times() {
        assert_eq!(parse_rfc3339("1970-01-01T00:00:00Z"), Some(0.0));
        assert_eq!(parse_rfc3339("2026-02-16T06:56:51Z"), Some(1_771_225_011.0));
        assert_eq!(
            parse_rfc3339("2026-02-16T07:56:51+01:00"),
            Some(1_771_225_011.0)
        );
        assert_eq!(
            parse_rfc3339("2000-02-29T12:00:00.25Z"),
            Some(951_825_600.25)
        );
        assert_eq!(parse_rfc3339("1969-12-31T23:59:59Z"), Some(-1.0));
        for bad in [
            "",
            "2026-02-16",
            "2026-02-16T06:56:51",
            "2026-13-01T00:00:00Z",
            "2026-02-16T06:56:51Zx",
        ] {
            assert_eq!(parse_rfc3339(bad), None, "{bad}");
        }
    }

    #[test]
    fn clearing_the_cache_keeps_folder_listings() {
        let (client, artist) = cached_client("clear", 500, 0);
        let file = client.cache_path(&artist.join("1.jpg"));
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, b"jpeg").unwrap();
        assert_eq!(client.cache_stats().files, 1);
        client.clear_cache().unwrap();
        assert!(!file.exists());
        assert_eq!(client.cache_stats().files, 0);
        client.dir_mem_cache.lock().unwrap().clear();
        assert!(
            client.cached_dir(&artist).is_some(),
            "listing survives on disk"
        );
    }
}
