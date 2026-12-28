//! Bridge to the cloud browser: the macOS window for picking a remote folder
//! or file to view. The window is written in Swift (`macos/CloudBrowser`,
//! built into a static library by `build.rs`). Rust keeps everything else:
//! the rclone client with its listing cache, and the viewer.
//!
//! Rust calls into Swift through `kagami_browser_init` / `_show` / `_toggle`.
//! Swift asks Rust for data through one C function, [`kagami_host_call`],
//! which takes a JSON request (`{"op": ..., ...}`) and returns
//! `{"ok": ...}` or `{"error": "..."}` as a string that Swift hands back to
//! [`kagami_host_free`]. Swift makes slow requests (listing remotes,
//! refreshing a folder, cache statistics) from a background thread;
//! `RcloneClient` is thread-safe. `view` and `viewLocal` must come from the
//! main thread, since they bring the viewer window forward.

use std::cell::{Cell, RefCell};
use std::ffi::{CStr, CString, c_char};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use crossbeam_channel::Sender;
use objc2::MainThreadMarker;
use objc2::rc::Retained;
use objc2_app_kit::NSWindow;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::rclone::{RcloneClient, RcloneSpec, RemoteEntry};

/// What the browser asks the viewer to show.
#[derive(Debug, Clone)]
pub enum ViewerCommand {
    /// Local files or folders, starting at `target` when given.
    OpenLocal {
        paths: Vec<PathBuf>,
        target: Option<PathBuf>,
    },
    /// A remote folder, starting at `target` when given.
    OpenRemote {
        folder: RcloneSpec,
        target: Option<RcloneSpec>,
    },
}

struct Host {
    rclone: Arc<RcloneClient>,
    viewer_tx: Sender<ViewerCommand>,
    egui_ctx: eframe::egui::Context,
}

static HOST: OnceLock<Host> = OnceLock::new();

thread_local! {
    /// The viewer's window; only touched on the main thread.
    static VIEWER_WINDOW: RefCell<Option<Retained<NSWindow>>> = const { RefCell::new(None) };
    /// Whether the viewer is being kept out of sight until something is
    /// viewed; see `hold_back_viewer`.
    static VIEWER_HELD_BACK: Cell<bool> = const { Cell::new(false) };
}

unsafe extern "C" {
    fn kagami_browser_init();
    fn kagami_browser_show();
    fn kagami_browser_toggle();
}

/// Set up the browser window and the app's menu bar. Call once, on the main
/// thread, before `show` or `toggle`.
pub fn init(
    _mtm: MainThreadMarker,
    rclone: Arc<RcloneClient>,
    viewer_tx: Sender<ViewerCommand>,
    viewer_window: Option<Retained<NSWindow>>,
    egui_ctx: eframe::egui::Context,
) {
    let fresh = HOST
        .set(Host {
            rclone,
            viewer_tx,
            egui_ctx,
        })
        .is_ok();
    if !fresh {
        return;
    }
    VIEWER_WINDOW.with(|w| *w.borrow_mut() = viewer_window);
    // SAFETY: called on the main thread, as the Swift side requires.
    unsafe { kagami_browser_init() };
}

/// Keep the viewer window out of sight when Kagami starts with only the
/// browser. eframe shows the viewer after painting its first frame whatever
/// it was built with, so make it transparent until then and hide it properly
/// in `settle_viewer`.
pub fn hold_back_viewer() {
    let held = VIEWER_WINDOW.with(|w| w.borrow().as_ref().map(|w| w.setAlphaValue(0.0)).is_some());
    VIEWER_HELD_BACK.with(|h| h.set(held));
}

/// Call every frame. Once eframe has shown the held-back viewer, hide it and
/// give the browser back the focus. Returns whether it is still waiting to,
/// so the caller can ask for another frame.
pub fn settle_viewer() -> bool {
    if !VIEWER_HELD_BACK.with(Cell::get) {
        return false;
    }
    let Some(window) = VIEWER_WINDOW.with(|w| w.borrow().clone()) else {
        return false;
    };
    if !window.isVisible() {
        return true;
    }
    VIEWER_HELD_BACK.with(|h| h.set(false));
    window.orderOut(None);
    window.setAlphaValue(1.0);
    show();
    false
}

/// Stop holding the viewer back: it is about to show something.
pub fn release_viewer() {
    if VIEWER_HELD_BACK.with(|h| h.replace(false))
        && let Some(window) = VIEWER_WINDOW.with(|w| w.borrow().clone())
    {
        window.setAlphaValue(1.0);
    }
}

/// Bring the browser window to the front.
pub fn show() {
    if HOST.get().is_some() {
        // SAFETY: the browser was initialized, on this (main) thread.
        unsafe { kagami_browser_show() };
    }
}

/// Show the browser window, or hide it if it is showing.
pub fn toggle() {
    if HOST.get().is_some() {
        // SAFETY: as in `show`.
        unsafe { kagami_browser_toggle() };
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Request {
    /// The rclone config and download cache in use.
    Config,
    SetConfig {
        path: String,
    },
    Remotes,
    /// A folder's cached listing, without touching the network.
    Cached {
        remote: String,
        path: String,
    },
    /// Whether a folder's cached listing is recent enough to show as is.
    IsFresh {
        remote: String,
        path: String,
    },
    /// Bring a folder's listing up to date (see `RcloneClient::refresh_dir`).
    Refresh {
        remote: String,
        path: String,
        force: bool,
    },
    /// Where a remote file's downloaded copy is, if it has one.
    CachedFile {
        remote: String,
        path: String,
        size: i64,
    },
    CacheStats,
    ClearCache,
    View {
        remote: String,
        path: String,
        target: Option<String>,
    },
    ViewLocal {
        paths: Vec<String>,
        target: Option<String>,
    },
    /// Which of these file names the viewer can show.
    Viewable {
        names: Vec<String>,
    },
    ViewerVisible,
}

/// A folder entry as the browser shows it.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Entry<'a> {
    name: &'a str,
    size: i64,
    is_dir: bool,
    /// Seconds since 1970.
    modified: Option<f64>,
    /// Whether the viewer can show it (a folder always can).
    viewable: bool,
}

fn entries_json(entries: &[RemoteEntry]) -> Value {
    let list: Vec<Entry> = entries
        .iter()
        .map(|e| Entry {
            name: &e.name,
            size: e.size,
            is_dir: e.is_dir,
            modified: e.mod_time_secs(),
            viewable: e.is_dir || is_viewable(Path::new(&e.name)),
        })
        .collect();
    json!(list)
}

fn is_viewable(p: &Path) -> bool {
    crate::is_media_name(p) || crate::archive::is_archive_file(p) || crate::pdf::is_pdf_file(p)
}

fn handle(host: &Host, req: Request) -> Result<Value, String> {
    let rclone = &host.rclone;
    let path_str = |p: &Path| p.to_string_lossy().into_owned();
    Ok(match req {
        Request::Config => json!({
            "config": rclone.config_path().map(|p| path_str(&p)),
            "cache": path_str(rclone.cache_root()),
        }),
        Request::SetConfig { path } => {
            rclone.set_config_path(Some(PathBuf::from(path)));
            json!({})
        }
        Request::Remotes => {
            let remotes = rclone.list_remotes().map_err(|e| e.to_string())?;
            let list: Vec<Value> = remotes
                .iter()
                .map(|r| json!({ "name": r.name, "kind": r.kind }))
                .collect();
            json!(list)
        }
        Request::Cached { remote, path } => match rclone.cached_dir(&RcloneSpec::new(remote, path))
        {
            Some((entries, fresh)) => json!({ "entries": entries_json(&entries), "fresh": fresh }),
            None => json!({ "entries": null, "fresh": false }),
        },
        Request::IsFresh { remote, path } => {
            let cached = rclone.cached_dir(&RcloneSpec::new(remote, path));
            json!(cached.is_some_and(|(_, fresh)| fresh))
        }
        Request::Refresh {
            remote,
            path,
            force,
        } => {
            let spec = RcloneSpec::new(remote, path);
            match rclone
                .refresh_dir(&spec, force)
                .map_err(|e| e.to_string())?
            {
                Some(entries) => json!({ "entries": entries_json(&entries) }),
                None => json!({ "entries": null }),
            }
        }
        Request::CachedFile { remote, path, size } => {
            let spec = RcloneSpec::new(remote, path);
            let size = u64::try_from(size).ok().filter(|&s| s > 0);
            json!({ "path": rclone.cached_file(&spec, size).map(|p| path_str(&p)) })
        }
        Request::CacheStats => {
            let s = rclone.cache_stats();
            json!({ "files": s.files, "bytes": s.bytes })
        }
        Request::ClearCache => {
            rclone.clear_cache().map_err(|e| e.to_string())?;
            json!({})
        }
        Request::View {
            remote,
            path,
            target,
        } => {
            let target = target.map(|t| RcloneSpec::new(remote.clone(), t));
            let folder = RcloneSpec::new(remote, path);
            show_viewer(host, ViewerCommand::OpenRemote { folder, target })?;
            json!({})
        }
        Request::ViewLocal { paths, target } => {
            let paths = paths.into_iter().map(PathBuf::from).collect();
            let target = target.map(PathBuf::from);
            show_viewer(host, ViewerCommand::OpenLocal { paths, target })?;
            json!({})
        }
        Request::Viewable { names } => {
            json!(
                names
                    .iter()
                    .map(|n| is_viewable(Path::new(n)))
                    .collect::<Vec<_>>()
            )
        }
        Request::ViewerVisible => {
            MainThreadMarker::new().ok_or("not on the main thread")?;
            let visible =
                VIEWER_WINDOW.with(|w| w.borrow().as_ref().is_some_and(|w| w.isVisible()));
            json!(visible)
        }
    })
}

fn show_viewer(host: &Host, cmd: ViewerCommand) -> Result<(), String> {
    MainThreadMarker::new().ok_or("not on the main thread")?;
    host.viewer_tx.send(cmd).map_err(|e| e.to_string())?;
    let window = VIEWER_WINDOW.with(|w| w.borrow().clone());
    if let Some(w) = window {
        release_viewer();
        w.makeKeyAndOrderFront(None);
    }
    host.egui_ctx
        .send_viewport_cmd(eframe::egui::ViewportCommand::Visible(true));
    host.egui_ctx.request_repaint();
    Ok(())
}

/// The one entry point Swift calls; see the module docs. Never unwinds.
///
/// # Safety
/// `request` must be a NUL-terminated string, and the result must be passed
/// to [`kagami_host_free`] exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kagami_host_call(request: *const c_char) -> *mut c_char {
    let reply = std::panic::catch_unwind(|| {
        let Some(host) = HOST.get() else {
            return Err("Kagami isn't ready".to_string());
        };
        if request.is_null() {
            return Err("empty request".to_string());
        }
        // SAFETY: the caller passes a valid C string.
        let text = unsafe { CStr::from_ptr(request) }.to_string_lossy();
        let req: Request = serde_json::from_str(&text).map_err(|e| format!("bad request: {e}"))?;
        handle(host, req)
    });
    let reply = match reply {
        Ok(Ok(value)) => json!({ "ok": value }),
        Ok(Err(message)) => json!({ "error": message }),
        Err(_) => json!({ "error": "internal error" }),
    };
    CString::new(reply.to_string())
        .unwrap_or_default()
        .into_raw()
}

/// Free a string returned by [`kagami_host_call`].
///
/// # Safety
/// `reply` must come from `kagami_host_call` and not have been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kagami_host_free(reply: *mut c_char) {
    if !reply.is_null() {
        // SAFETY: allocated by `CString::into_raw` in `kagami_host_call`.
        drop(unsafe { CString::from_raw(reply) });
    }
}
