//! BiliSave Pro 的 BT 引擎 FFI 层。
//!
//! 设计原则（和 PythonBridge 一致）：跨语言边界只传两种东西——
//! C 字符串（输入参数）和 JSON 字符串（返回值）。不做对象封送，
//! 内存由 `bt_string_free` 统一回收。
//!
//! 关键行为：`librqbit` 的 `add_torrent` 对磁力链接会**阻塞等待 DHT/tracker
//! 解析出元数据**（可能几十秒甚至失败）。所以 `bt_add_*` 不阻塞调用线程，
//! 而是把任务 spawn 到内部 runtime，立即返回一个 `job` 键；Swift 侧轮询
//! `bt_list` 拿进度。

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::sync::{Arc, Mutex, OnceLock};

use librqbit::api::TorrentIdOrHash;
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, ListenerMode, ListenerOptions, ManagedTorrent, Session, SessionOptions,
    SessionPersistenceConfig,
};
use serde_json::{json, Value};

/// librqbit 根导出里没有 `TorrentId` 和 `ManagedTorrentHandle` 这两个名字，
/// 手动还原（TorrentId 就是 usize，handle 就是 Arc<ManagedTorrent>）。
type TorrentId = usize;
type ManagedTorrentHandle = Arc<ManagedTorrent>;

struct Global {
    rt: tokio::runtime::Runtime,
    session: Arc<Session>,
    jobs: Mutex<HashMap<String, JobState>>,
    priority_reads: Mutex<HashMap<TorrentId, Arc<PriorityRead>>>,
    /// 是否成功监听了入站端口。false 表示降级成「仅出站」，peer 会少很多。
    can_listen: bool,
    /// 下载根目录（用于拼出文件的真实路径，供"分享到文件"等功能使用）
    data_dir: String,
}

struct PriorityRead {
    file_id: usize,
    cancel: tokio_util::sync::CancellationToken,
}

#[derive(Clone)]
enum JobState {
    Pending(tokio_util::sync::CancellationToken),
    Done(TorrentId, bool),
    Failed(String),
}

static GLOBAL: OnceLock<Global> = OnceLock::new();

/// 最近一次失败原因（供 Swift 显示，避免只给一个错误码）
static LAST_ERROR: Mutex<Option<String>> = Mutex::new(None);

fn set_last_error(code: i32, msg: impl Into<String>) -> i32 {
    let msg = msg.into();
    eprintln!("[bt] {msg}");
    *LAST_ERROR.lock().unwrap() = Some(msg);
    code
}

/// 从 catch_unwind 的 payload 里取出可读的 panic 消息
fn panic_msg(payload: &Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else {
        "未知 panic".to_string()
    }
}

/// 取最近一次失败原因。调用方负责 bt_string_free。
#[no_mangle]
pub extern "C" fn bt_last_error() -> *mut c_char {
    let msg = LAST_ERROR.lock().unwrap().clone().unwrap_or_default();
    to_c(msg)
}

// MARK: - 工具

fn c_to_string(p: *const c_char) -> String {
    if p.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
    }
}

fn to_c(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

fn ok_json(v: Value) -> *mut c_char {
    to_c(json!({"ok": true, "data": v}).to_string())
}

fn err_json(msg: &str) -> *mut c_char {
    to_c(json!({"ok": false, "error": msg}).to_string())
}

fn find_handle(session: &Arc<Session>, id: TorrentId) -> Option<ManagedTorrentHandle> {
    let found = std::cell::RefCell::new(None);
    session.with_torrents(|iter| {
        for (tid, handle) in iter {
            if tid == id {
                *found.borrow_mut() = Some(handle.clone());
                break;
            }
        }
    });
    found.into_inner()
}

fn job_key(prefix: &str) -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("{prefix}-{nanos}")
}

// MARK: - 生命周期

/// 修正 session.json 里过期的 output_folder（iOS 重装会换容器 UUID）。
///
/// librqbit 持久化时把输出目录存成绝对路径，重装后这个路径指向旧容器，
/// 恢复任务时会因为目录对不上而失败。这里在加载前统一改写成当前下载目录。
fn fix_persisted_output_folder(persistence_dir: &std::path::Path, dir: &str) {
    let file = persistence_dir.join("session.json");
    let Ok(raw) = std::fs::read_to_string(&file) else {
        return;
    };
    let Ok(mut value) = serde_json::from_str::<Value>(&raw) else {
        return;
    };

    let current = format!("{}/", dir.trim_end_matches('/'));
    let mut changed = false;
    if let Some(torrents) = value.get_mut("torrents").and_then(|t| t.as_object_mut()) {
        for (_, item) in torrents.iter_mut() {
            if let Some(obj) = item.as_object_mut() {
                let old = obj
                    .get("output_folder")
                    .and_then(|v| v.as_str())
                    .unwrap_or_default()
                    .to_string();
                let path = std::path::Path::new(&old);
                if path.starts_with(dir) { continue; }
                let old_root = path.ancestors().find(|p| p.ends_with("Documents/Downloads"));
                if let Some(relative) = old_root.and_then(|root| path.strip_prefix(root).ok()) {
                    let relocated = std::path::Path::new(&current).join(relative);
                    obj.insert("output_folder".to_string(), json!(relocated));
                    changed = true;
                }
            }
        }
    }

    if changed {
        match serde_json::to_string(&value) {
            Ok(updated) => {
                let _ = std::fs::write(&file, updated);
                eprintln!("[bt] 已修正持久化任务里的旧输出目录 → {current}");
            }
            Err(e) => eprintln!("[bt] 修正 session.json 失败：{e}"),
        }
    }
}

/// 组装 SessionOptions。
///
/// 两个要点：
/// 1. `listen` 默认是 None（不监听），必须显式给 ListenerOptions，否则只能出站连、peer 少；
/// 2. `persistence` + `fastresume` 让任务在 App 重启后恢复（不配的话每次启动任务全丢）。
fn build_session_options(
    can_listen: bool,
    with_persistence: bool,
    persistence_dir: &std::path::Path,
    down_bps: u32,
    up_bps: u32,
) -> SessionOptions {
    let mut opts = SessionOptions {
        // Local Service Discovery 用 mDNS 组播，iOS 上可能长期挂起
        disable_local_service_discovery: true,
        blocklist_url: None,
        allowlist_url: None,
        fastresume: with_persistence,
        persistence: if with_persistence {
            Some(SessionPersistenceConfig::Json {
                folder: Some(persistence_dir.to_path_buf()),
            })
        } else {
            None
        },
        ratelimits: librqbit::limits::LimitsConfig {
            download_bps: std::num::NonZeroU32::new(down_bps),
            upload_bps: std::num::NonZeroU32::new(up_bps),
        },
        ..Default::default()
    };
    if can_listen {
        // 开 TCP + UPnP 端口映射：能显著增加「别人主动连进来」的机会（peer 数直接涨）
        // 注：uTP（UDP）暂时不开——iOS 上 UDP 打洞成功率不稳，且会增加变量。
        opts.listen = Some(ListenerOptions {
            mode: ListenerMode::TcpAndUtp,
            enable_upnp_port_forwarding: true,
            ..Default::default()
        });
    }
    opts
}

/// 初始化引擎。`data_dir` 是下载目录。返回 0 表示成功。
/// 幂等：已初始化时直接返回 0。
#[no_mangle]
pub extern "C" fn bt_init(data_dir: *const c_char) -> i32 {
    bt_init_ex(data_dir, 0, 0)
}

/// 带限速的初始化。`down_bps` / `up_bps` 为 0 表示不限速。
#[no_mangle]
pub extern "C" fn bt_init_ex(data_dir: *const c_char, down_bps: u32, up_bps: u32) -> i32 {
    if GLOBAL.get().is_some() {
        return 0;
    }
    let dir = c_to_string(data_dir);

    // 目录先自己建好：受限沙箱/LiveContainer 里路径可能不可写，先给明确错误
    if let Err(e) = std::fs::create_dir_all(&dir) {
        return set_last_error(-3, format!("下载目录不可用：{e}（{dir}）"));
    }

    // 装一个 panic hook，把真实 panic 信息写进 LAST_ERROR 并打到 stderr。
    // 之前只写"可能是时钟问题"，把真机问题也误判了，这次保留原始信息。
    static HOOK: std::sync::Once = std::sync::Once::new();
    HOOK.call_once(|| {
        std::panic::set_hook(Box::new(|info| {
            let msg = info.to_string();
            eprintln!("[bt] PANIC: {msg}");
            *LAST_ERROR.lock().unwrap() = Some(format!("panic: {msg}"));
        }));
    });

    // 2) 建 runtime
    //
    // 用 enable_all()（IO + time）。time driver 创建时会调 std::time::Instant::now()，
    // 而 iOS 不支持它用的 CLOCK_UPTIME_RAW —— 这个由 App 侧的 App/ClockCompat.c
    // 拦截 clock_gettime 并映射到 CLOCK_MONOTONIC 解决，所以这里可以正常开 time。
    // librqbit 内部依赖 tokio::time::interval，必须开。
    let rt = match std::panic::catch_unwind(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
    }) {
        Ok(Ok(rt)) => rt,
        Ok(Err(e)) => {
            return set_last_error(-1, format!("运行时创建失败：{e}"));
        }
        Err(payload) => {
            let msg = panic_msg(&payload);
            return set_last_error(-1, format!("运行时创建 panic：{msg}"));
        }
    };
    eprintln!("[bt] A: runtime 已建");

    // 端口探测放在 async 块外，结果要存进 Global 供 UI 展示
    let can_listen = std::net::TcpListener::bind(("0.0.0.0", 0)).is_ok();
    if !can_listen {
        eprintln!("[bt] 端口监听被拒绝，降级为仅出站模式（peer 会明显变少）");
    }

    // 任务持久化目录：放在下载根目录下的 .session（App 重启后任务能恢复）
    let persistence_dir = std::path::PathBuf::from(&dir).join(".session");

    // iOS 每次重装 App 都会换数据容器的 UUID，而 session.json 里存的是**绝对路径**，
    // 不修正的话重装后所有历史任务都恢复不出来。这里把 output_folder 重写成当前路径。
    fix_persisted_output_folder(&persistence_dir, &dir);

    let open = |mode: Option<ListenerMode>| {
        let mut options = build_session_options(mode.is_some(), true, &persistence_dir, down_bps, up_bps);
        if let (Some(listener), Some(mode)) = (&mut options.listen, mode) {
            listener.mode = mode;
        }
        rt.block_on(Session::new_with_opts(dir.clone().into(), options))
    };
    let (session, can_listen) = match can_listen.then(|| open(Some(ListenerMode::TcpAndUtp))
        .or_else(|_| open(Some(ListenerMode::TcpOnly)))) {
        Some(Ok(session)) => (session, true),
        _ => match open(None) {
            Ok(session) => (session, false),
            Err(error) => return set_last_error(-2, format!("会话创建失败：{error:#}")),
        }
    };
    eprintln!("[bt] B: session 已建");
    let _ = GLOBAL.set(Global {
        rt,
        session,
        jobs: Mutex::new(HashMap::new()),
        priority_reads: Mutex::new(HashMap::new()),
        can_listen,
        data_dir: dir.clone(),
    });
    eprintln!("[bt] 引擎已初始化");
    0
}

#[no_mangle]
pub extern "C" fn bt_shutdown() {
    // iOS 进程结束时 runtime 随进程回收，无需显式 shutdown；
    // 这里留空，避免 tokio Runtime 的生命周期语义在 FFI 边界上踩坑。
}

// MARK: - 添加任务（异步，不阻塞）

/// Cache only the verified info dictionary. Tracker URLs can contain account keys.
fn cache_metadata(path: &std::path::Path, bytes: &[u8]) {
    let Ok(meta) = librqbit::torrent_from_bytes(bytes) else { return };
    let raw = meta.info.raw_bytes.as_ref();
    if raw.len() > 2 * 1024 * 1024 { return; }
    let Some(dir) = path.parent() else { return };
    if std::fs::create_dir_all(dir).is_err() { return; }
    let encoded = [b"d4:info".as_slice(), raw, b"e"].concat();
    let temp = path.with_extension(job_key("tmp"));
    if std::fs::write(&temp, encoded).and_then(|_| std::fs::rename(&temp, path)).is_err() {
        let _ = std::fs::remove_file(temp);
        return;
    }
    let Ok(entries) = dir.read_dir() else { return };
    let mut entries: Vec<_> = entries.flatten()
        .filter(|e| e.path().extension().is_some_and(|ext| ext == "torrent"))
        .collect();
    entries.sort_by_key(|e| e.metadata().and_then(|m| m.modified()).ok());
    for entry in entries.iter().rev().skip(16) { let _ = std::fs::remove_file(entry.path()); }
}

#[no_mangle]
pub extern "C" fn bt_add_magnet(magnet: *const c_char) -> *mut c_char {
    let Some(g) = GLOBAL.get() else {
        return err_json("引擎未初始化");
    };
    let magnet = c_to_string(magnet);
    if magnet.is_empty() {
        return err_json("磁力链接为空");
    }
    let key = job_key("m");
    let cancel = tokio_util::sync::CancellationToken::new();
    g.jobs.lock().unwrap().insert(key.clone(), JobState::Pending(cancel.clone()));
    let key_in_task = key.clone();
    g.rt.spawn(async move {
        // A list-only lookup can be dropped at any await without registering a torrent.
        let hints: Option<Vec<std::net::SocketAddr>> = url::Url::parse(&magnet).ok().map(|url| {
            url.query_pairs().filter(|(k, _)| k == "x.pe")
                .filter_map(|(_, value)| value.parse::<std::net::SocketAddr>().ok())
                .take(64).collect()
        });
        let parsed = librqbit::Magnet::parse(&magnet).ok();
        let hash = parsed.as_ref().and_then(|m| m.as_id20());
        if let Some(handle) = hash.and_then(|h| g.session.get(TorrentIdOrHash::Hash(h))) {
            if let Some(slot) = g.jobs.lock().unwrap().get_mut(&key_in_task) {
                *slot = JobState::Done(handle.id(), false);
            }
            return;
        }
        let path = hash.map(|h| std::path::Path::new(&g.data_dir)
            .join(".session/metadata-cache").join(format!("{}.torrent", h.as_string())));
        let cached = path.as_ref().and_then(|p| std::fs::read(p).ok()).filter(|bytes| {
            librqbit::torrent_from_bytes(bytes).ok().map(|m| m.info_hash) == hash
        });
        let source = cached.map(AddTorrent::from_bytes).unwrap_or_else(|| AddTorrent::from_url(magnet));
        let lookup = g.session.add_torrent(source, Some(AddTorrentOptions {
            list_only: true, initial_peers: hints.clone(),
            only_files: parsed.as_ref().and_then(|m| m.get_select_only()), ..Default::default()
        }));
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => return,
            result = lookup => result,
        };
        let result = match result {
            Ok(AddTorrentResponse::ListOnly(info)) => {
                if let Some(path) = path { cache_metadata(&path, &info.torrent_bytes); }
                let mut peers = info.seen_peers;
                peers.extend(hints.unwrap_or_default());
                peers.sort_unstable();
                peers.dedup();
                g.session.add_torrent(AddTorrent::from_bytes(info.torrent_bytes), Some(AddTorrentOptions {
                    initial_peers: Some(peers), only_files: info.only_files,
                    trackers: parsed.map(|m| m.trackers),
                    output_folder: Some(info.output_folder.to_string_lossy().into_owned()),
                    overwrite: true, ..Default::default()
                })).await
            }
            other => other,
        };
        let state = match result {
            Ok(AddTorrentResponse::Added(id, _)) => JobState::Done(id, true),
            Ok(AddTorrentResponse::AlreadyManaged(id, _)) => JobState::Done(id, false),
            Ok(_) => JobState::Failed("未获取到种子信息".into()),
            Err(e) => JobState::Failed(e.to_string()),
        };
        if let Some(slot) = g.jobs.lock().unwrap().get_mut(&key_in_task) {
            *slot = state;
            return;
        }
        // Cancel raced the final registration. Never remove a pre-existing transfer or its files.
        if let JobState::Done(id, true) = state {
            let _ = g.session.delete(TorrentIdOrHash::Id(id), false).await;
        }
    });

    ok_json(json!({ "job": key }))
}

#[no_mangle]
pub extern "C" fn bt_cancel_job(key: *const c_char) -> i32 {
    let Some(g) = GLOBAL.get() else { return -1 };
    let state = g.jobs.lock().unwrap().remove(&c_to_string(key));
    match state {
        Some(JobState::Pending(token)) => token.cancel(),
        Some(JobState::Done(id, true)) => return bt_delete(id, 0),
        Some(_) => (),
        None => return -2,
    }
    0
}

#[no_mangle]
pub extern "C" fn bt_add_file(path: *const c_char) -> *mut c_char {
    let Some(g) = GLOBAL.get() else {
        return err_json("引擎未初始化");
    };
    let path = c_to_string(path);
    let bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(e) => return err_json(&format!("读取种子文件失败: {e}")),
    };

    // .torrent 文件元数据就绪，add_torrent 会立即返回，直接 block_on 即可
    let session = g.session.clone();
    let result = g.rt.block_on(session.add_torrent(
        AddTorrent::from_bytes(bytes),
        Some(AddTorrentOptions {
            paused: false,
            overwrite: true,
            ..Default::default()
        }),
    ));
    match result {
        Ok(resp) => match resp.into_handle() {
            Some(h) => ok_json(json!({ "id": h.id() })),
            None => err_json("不是可下载的种子"),
        },
        Err(e) => err_json(&e.to_string()),
    }
}

// MARK: - 查询

#[no_mangle]
pub extern "C" fn bt_list() -> *mut c_char {
    let Some(g) = GLOBAL.get() else {
        return err_json("引擎未初始化");
    };
    let priorities: HashMap<_, _> = g.priority_reads.lock().unwrap().iter()
        .map(|(id, read)| (*id, read.file_id)).collect();
    // with_torrents 的回调是 Fn（不可变捕获），用 RefCell 在内部收集
    let torrents = std::cell::RefCell::new(Vec::new());
    g.session.with_torrents(|iter| {
        for (id, handle) in iter {
            let stats = serde_json::to_value(handle.stats()).unwrap_or(Value::Null);
            // The endpoint may contain private tracker credentials; expose host and port only.
            let mut trackers: Vec<_> = handle.shared().trackers.iter()
                .filter_map(|url| {
                    let host = url.host_str()?;
                    Some(match url.port() {
                        Some(port) => format!("{}://{host}:{port}", url.scheme()),
                        None => format!("{}://{host}", url.scheme()),
                    })
                }).collect();
            trackers.sort_unstable();
            trackers.dedup();
            torrents.borrow_mut().push(json!({
                "id": id,
                "tracker_hosts": trackers,
                "priority_file": priorities.get(&id),
                "name": handle.name().unwrap_or_default(),
                "stats": stats,
            }));
        }
    });

    let jobs: Vec<Value> = {
        let mut guard = g.jobs.lock().unwrap();
        // 已成功的作业已被 session 里的 torrent 取代，清掉避免列表无限增长
        let snapshot = guard
            .iter()
            .map(|(key, state)| {
                let (status, id, error) = match state {
                    JobState::Pending(_) => ("pending", None, None),
                    JobState::Done(id, true) => ("done", Some(*id), None),
                    JobState::Done(_, false) => ("existing", None, None),
                    JobState::Failed(e) => ("failed", None, Some(e.clone())),
                };
                json!({ "key": key, "status": status, "id": id, "error": error })
            })
            .collect();
        guard.retain(|_, state| !matches!(state, JobState::Done(..)));
        snapshot
    };

    let torrents = torrents.into_inner();
    to_c(
        json!({
            "torrents": torrents,
            "jobs": jobs,
            // false = 只能主动连别人，别人连不进来，peer 数会明显偏少
            "listen": g.can_listen,
        })
        .to_string(),
    )
}

// MARK: - 控制

fn stop_priority_read(g: &Global, id: TorrentId) {
    if let Some(read) = g.priority_reads.lock().unwrap().remove(&id) {
        read.cancel.cancel();
    }
}

/// A single foreground priority reader per torrent. librqbit reserves pieces
/// near active stream positions before considering the regular piece queue.
#[no_mangle]
pub extern "C" fn bt_prioritize_file(id: usize, file_id: usize) -> i32 {
    let Some(g) = GLOBAL.get() else { return -1 };
    let Some(handle) = find_handle(&g.session, id) else { return -2 };
    let stats = handle.stats();
    if stats.finished || stats.live.is_none()
        || !handle.with_metadata(|m| file_id < m.file_infos.len()).unwrap_or(false)
        || handle.only_files().is_some_and(|files| !files.contains(&file_id))
    {
        return -3;
    }

    let read = Arc::new(PriorityRead {
        file_id,
        cancel: tokio_util::sync::CancellationToken::new(),
    });
    if let Some(old) = g.priority_reads.lock().unwrap().insert(id, read.clone()) {
        old.cancel.cancel();
    }

    g.rt.spawn(async move {
        let drain = async {
            let mut stream = handle.stream(file_id).await?;
            tokio::io::copy(&mut stream, &mut tokio::io::sink()).await?;
            Ok::<_, anyhow::Error>(())
        };
        tokio::select! {
            biased;
            _ = read.cancel.cancelled() => (),
            _ = drain => (),
        }
        // A previous reader can finish after a replacement starts.
        let mut active = g.priority_reads.lock().unwrap();
        if active.get(&id).is_some_and(|current| Arc::ptr_eq(current, &read)) {
            active.remove(&id);
        }
    });
    0
}

#[no_mangle]
pub extern "C" fn bt_clear_priority(id: usize) {
    if let Some(g) = GLOBAL.get() { stop_priority_read(g, id); }
}

#[no_mangle]
pub extern "C" fn bt_pause(id: usize) -> i32 {
    let Some(g) = GLOBAL.get() else {
        return -1;
    };
    let Some(handle) = find_handle(&g.session, id) else {
        return -2;
    };
    stop_priority_read(g, id);
    match g.rt.block_on(g.session.pause(&handle)) {
        Ok(()) => 0,
        Err(_) => -3,
    }
}

#[no_mangle]
pub extern "C" fn bt_resume(id: usize) -> i32 {
    let Some(g) = GLOBAL.get() else {
        return -1;
    };
    let Some(handle) = find_handle(&g.session, id) else {
        return -2;
    };
    match g.rt.block_on(g.session.unpause(&handle)) {
        Ok(()) => 0,
        Err(_) => -3,
    }
}

/// 取某个文件在本地的绝对路径（用于"分享到文件"、导出等）。
/// 文件不存在或元数据未就绪时返回空串。
#[no_mangle]
pub extern "C" fn bt_file_path(id: usize, file_id: usize) -> *mut c_char {
    let Some(g) = GLOBAL.get() else {
        return to_c(String::new());
    };
    let Some(handle) = find_handle(&g.session, id) else {
        return to_c(String::new());
    };

    let path = handle
        .with_metadata(|m| {
            let Some(info) = m.file_infos.get(file_id) else {
                return String::new();
            };
            // 多文件种子在下载根目录下用种子名做子目录；单文件直接在根目录
            let mut full = std::path::PathBuf::from(&g.data_dir);
            if m.file_infos.len() > 1 {
                if let Some(name) = m.info.name() {
                    if !name.is_empty() {
                        full.push(name.as_ref());
                    }
                }
            }
            full.push(&info.relative_filename);
            full.to_string_lossy().into_owned()
        })
        .unwrap_or_default();

    to_c(path)
}

/// 设置任务只下载哪些文件（其余跳过）。`files_json` 形如 `"[0,2,5]"`；
/// 传 `"[]"` 表示恢复成全下（用文件总数补齐）。
#[no_mangle]
pub extern "C" fn bt_set_only_files(id: usize, files_json: *const c_char) -> i32 {
    let Some(g) = GLOBAL.get() else {
        return -1;
    };
    let Some(handle) = find_handle(&g.session, id) else {
        return -2;
    };
    let raw = c_to_string(files_json);
    let indexes: Vec<usize> = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(_) => return -3,
    };
    let set: std::collections::HashSet<usize> = if indexes.is_empty() {
        let count = handle
            .with_metadata(|m| m.file_infos.len())
            .unwrap_or(0);
        (0..count).collect()
    } else {
        indexes.into_iter().collect()
    };
    let removed_priority = g.priority_reads.lock().unwrap().get(&id)
        .is_some_and(|read| !set.contains(&read.file_id));
    if removed_priority { stop_priority_read(g, id); }
    match g.rt.block_on(g.session.update_only_files(&handle, &set)) {
        Ok(()) => 0,
        Err(e) => set_last_error(-4, format!("设置下载文件失败：{e:#}")),
    }
}

/// 删除任务。`delete_files` 非 0 时同时删除已下载文件。
#[no_mangle]
pub extern "C" fn bt_delete(id: usize, delete_files: i32) -> i32 {
    let Some(g) = GLOBAL.get() else {
        return -1;
    };
    stop_priority_read(g, id);
    match g.rt.block_on(g.session.delete(TorrentIdOrHash::Id(id), delete_files != 0)) {
        Ok(()) => 0,
        Err(_) => -3,
    }
}

// MARK: - 内存

#[no_mangle]
pub extern "C" fn bt_string_free(p: *mut c_char) {
    if !p.is_null() {
        unsafe { drop(CString::from_raw(p)) };
    }
}

// MARK: - 文件列表

/// 列出某个任务里的文件（用于让用户选要播/要下的那个）。
#[no_mangle]
pub extern "C" fn bt_files(id: usize) -> *mut c_char {
    let Some(g) = GLOBAL.get() else {
        return err_json("引擎未初始化");
    };
    let Some(handle) = find_handle(&g.session, id) else {
        return err_json("任务不存在");
    };
    let files = handle
        .with_metadata(|m| {
            m.file_infos
                .iter()
                .enumerate()
                .map(|(i, f)| {
                    json!({
                        "id": i,
                        "name": f.relative_filename.to_string_lossy(),
                        "size": f.len,
                    })
                })
                .collect::<Vec<Value>>()
        })
        .unwrap_or_default();
    ok_json(json!({ "files": files }))
}

// MARK: - 边下边播：本地 HTTP 服务

mod http {
    use std::io::SeekFrom;

    use axum::body::Body;
    use axum::extract::{Path, State};
    use axum::http::{header, HeaderMap, StatusCode};
    use axum::response::Response;
    use axum::routing::get;
    use axum::Router;
    use tokio::io::{AsyncReadExt, AsyncSeekExt};
    use tokio_util::io::ReaderStream;

    use super::*;

    #[derive(Clone)]
    pub struct HttpState {
        pub session: Arc<Session>,
    }

    pub fn router(state: HttpState) -> Router {
        Router::new()
            .route("/stream/{id}/{file_id}", get(stream_handler))
            .with_state(state)
    }

    async fn stream_handler(
        State(state): State<HttpState>,
        Path((id, file_id)): Path<(usize, usize)>,
        headers: HeaderMap,
    ) -> Response {
        let Some(handle) = find_handle(&state.session, id) else {
            return StatusCode::NOT_FOUND.into_response();
        };

        // 文件长度与名字（决定 Content-Length / Content-Type）
        let info = handle
            .with_metadata(|m| {
                m.file_infos
                    .get(file_id)
                    .map(|f| (f.len, f.relative_filename.to_string_lossy().to_string()))
            })
            .ok()
            .flatten();
        let Some((total_len, file_name)) = info else {
            return StatusCode::NOT_FOUND.into_response();
        };

        let mut stream = match handle.clone().stream(file_id).await {
            Ok(s) => s,
            Err(_) => return StatusCode::INTERNAL_SERVER_ERROR.into_response(),
        };

        let content_type = guess_content_type(&file_name);

        match parse_range(&headers, total_len) {
            Some((start, end)) => {
                if stream.seek(SeekFrom::Start(start)).await.is_err() {
                    return StatusCode::INTERNAL_SERVER_ERROR.into_response();
                }
                let len = end - start + 1;
                let body = Body::from_stream(ReaderStream::new(stream.take(len)));
                Response::builder()
                    .status(StatusCode::PARTIAL_CONTENT)
                    .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{total_len}"))
                    .header(header::CONTENT_LENGTH, len)
                    .header(header::ACCEPT_RANGES, "bytes")
                    .header(header::CONTENT_TYPE, content_type)
                    .body(body)
                    .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
            }
            None => {
                let body = Body::from_stream(ReaderStream::new(stream));
                Response::builder()
                    .status(StatusCode::OK)
                    .header(header::CONTENT_LENGTH, total_len)
                    .header(header::ACCEPT_RANGES, "bytes")
                    .header(header::CONTENT_TYPE, content_type)
                    .body(body)
                    .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
            }
        }
    }

    /// 解析 `Range: bytes=start-end` / `bytes=start-` / `bytes=-suffix`
    fn parse_range(headers: &HeaderMap, total: u64) -> Option<(u64, u64)> {
        let raw = headers.get(header::RANGE)?.to_str().ok()?;
        let spec = raw.strip_prefix("bytes=")?;
        let (start_str, end_str) = spec.split_once('-')?;
        let start: u64 = start_str.trim().parse().ok()?;
        let end: u64 = if end_str.trim().is_empty() {
            total.saturating_sub(1)
        } else {
            end_str.trim().parse().ok()?
        };
        if start >= total {
            return None;
        }
        Some((start, end.min(total.saturating_sub(1))))
    }

    fn guess_content_type(name: &str) -> &'static str {
        let lower = name.to_ascii_lowercase();
        if lower.ends_with(".mp4") || lower.ends_with(".m4v") {
            "video/mp4"
        } else if lower.ends_with(".mkv") {
            "video/x-matroska"
        } else if lower.ends_with(".avi") {
            "video/x-msvideo"
        } else if lower.ends_with(".mov") {
            "video/quicktime"
        } else if lower.ends_with(".ts") {
            "video/mp2t"
        } else if lower.ends_with(".webm") {
            "video/webm"
        } else if lower.ends_with(".flac") {
            "audio/flac"
        } else if lower.ends_with(".mp3") {
            "audio/mpeg"
        } else {
            "application/octet-stream"
        }
    }
}

use axum::response::IntoResponse;

/// 启动本地流式服务，只监听 127.0.0.1。返回端口号，失败返回 <0。
#[no_mangle]
pub extern "C" fn bt_http_start() -> i32 {
    let Some(g) = GLOBAL.get() else {
        return -1;
    };
    if let Some(port) = *HTTP_PORT.lock().unwrap() {
        return port;
    }
    let state = http::HttpState {
        session: g.session.clone(),
    };
    let app = http::router(state);

    let listener = match g.rt.block_on(tokio::net::TcpListener::bind(("127.0.0.1", 0))) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("[bt] HTTP 监听失败: {e}");
            return -2;
        }
    };
    let port = match listener.local_addr() {
        Ok(a) => a.port() as i32,
        Err(_) => return -3,
    };
    g.rt.spawn(async move {
        if let Err(e) = axum::serve(listener, app).await {
            eprintln!("[bt] HTTP 服务退出: {e}");
        }
    });
    *HTTP_PORT.lock().unwrap() = Some(port);
    eprintln!("[bt] 流式服务已启动：127.0.0.1:{port}");
    port
}

static HTTP_PORT: Mutex<Option<i32>> = Mutex::new(None);

/// 取某个文件的播放 URL。id/file_id 非法时返回空串。
#[no_mangle]
pub extern "C" fn bt_http_url(id: usize, file_id: usize) -> *mut c_char {
    let port = HTTP_PORT.lock().unwrap().unwrap_or(0);
    if port == 0 {
        return to_c(String::new());
    }
    to_c(format!("http://127.0.0.1:{port}/stream/{id}/{file_id}"))
}
