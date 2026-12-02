//! The file-name index: every file and folder of the chosen folders, kept in memory as compact
//! columns (`store`), saved as a base file plus an append-only log (`persist`), read from disk by a
//! background scan and then kept current from the folder changes the app reports (`scan`), and
//! searched as you type (`query`, with plain-word queries read by `nl`).
//!
//! Why here and not in Swift: the search walk, the folder listings and the disk-usage scan live in this
//! crate, the index shares their folder rules, and a few million rows as Swift objects would cost
//! several times the memory of these columns.
//!
//! What it writes: the base file when a scan ends and when the log has grown past a quarter of it
//! (rare); otherwise only the log, a few dozen bytes per changed file. It does nothing while nothing
//! changes: there are no timers; work starts when the app reports a change or asks a question.

mod dups;
mod fold;
mod nl;
mod persist;
mod query;
mod scan;
mod store;

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Instant;

pub use dups::{IndexDupGroup, IndexDuplicateScan};
pub use nl::IndexParseContext;
pub use query::{IndexHit, IndexQuery};

use persist::{Config, Journal, Record};
use scan::Change;
use store::Store;

/// What the index covers.
#[derive(Clone, Debug, Default, PartialEq, Eq, uniffi::Record)]
pub struct IndexConfig {
    pub roots: Vec<String>,
    /// Folders (full paths) that are listed but not read.
    pub excludes: Vec<String>,
    /// Folders with these names, anywhere, are listed but not read (node_modules, caches…).
    pub skip_names: Vec<String>,
    /// Names the file-event journal the checkpoint belongs to; another one means the index is read again.
    pub journal: String,
}

impl From<&IndexConfig> for Config {
    fn from(c: &IndexConfig) -> Config {
        Config { roots: c.roots.clone(), excludes: c.excludes.clone(), skip_names: c.skip_names.clone(), journal: c.journal.clone() }
    }
}

impl From<&Config> for IndexConfig {
    fn from(c: &Config) -> IndexConfig {
        IndexConfig { roots: c.roots.clone(), excludes: c.excludes.clone(), skip_names: c.skip_names.clone(), journal: c.journal.clone() }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct IndexStats {
    /// False when another app holds the index folder: this index is kept in memory only.
    pub persistent: bool,
    /// "empty", "building" or "ready".
    pub phase: String,
    pub entries: u64,
    /// Rows found so far by a scan under way.
    pub scanned: u64,
    /// Counts up with every change to the index (a view that shows results refreshes when it moves).
    pub generation: u64,
    /// The file-event id the index is current to.
    pub checkpoint: u64,
    pub journal: String,
    pub mem_bytes: u64,
    pub base_bytes: u64,
    pub log_bytes: u64,
    /// Bytes written to the log since the app started (and to the base, apart).
    pub written_log: u64,
    pub written_base: u64,
    pub build_ms: u64,
    pub built_at: i64,
    pub roots: Vec<String>,
    pub excludes: Vec<String>,
    pub skip_names: Vec<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct IndexSearchOptions {
    /// Search inside this folder only.
    pub scope: Option<String>,
    pub subfolders: bool,
    pub include_hidden: bool,
    pub case_sensitive: bool,
    pub limit: u32,
    /// The letters in order count too when few names contain the word.
    pub fuzzy: bool,
    /// A kind and extensions chosen in the search options; they replace / join what the text asked.
    pub kind: Option<String>,
    pub exts: Vec<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct IndexAnswer {
    pub hits: Vec<IndexHit>,
    /// Rows that matched, also those past the limit.
    pub total: u64,
    /// How the text was read.
    pub query: IndexQuery,
    /// "regex" when the pattern does not compile, "scope" when the folder is not in the index.
    pub error: Option<String>,
}

#[derive(Default)]
struct Meta {
    cfg: Config,
    /// 0 empty, 1 building, 2 ready.
    phase: u8,
    built_at: i64,
    checkpoint: u64,
    base_id: u64,
    base_len: u64,
}

unsafe extern "C" {
    fn flock(fd: i32, op: i32) -> i32;
}

/// Takes the folder's lock for this process (None: another process, or another handle, has it).
fn lock_folder(dir: &Path) -> Option<std::fs::File> {
    use std::os::fd::AsRawFd;
    let f = std::fs::OpenOptions::new().write(true).create(true).truncate(false).open(dir.join("index.lock")).ok()?;
    // LOCK_EX | LOCK_NB
    (unsafe { flock(f.as_raw_fd(), 2 | 4) } == 0).then_some(f)
}

struct Inner {
    /// Held while this index owns its folder; without it (another app has the folder) the index lives in memory only.
    lock: Option<std::fs::File>,
    /// Set while `clear` waits for a long refresh: the refresh stops between folders.
    stopping: AtomicBool,
    dir: PathBuf,
    store: RwLock<Store>,
    meta: Mutex<Meta>,
    journal: Mutex<Option<Journal>>,
    /// One change to the index at a time (folder refreshes, uses, compaction).
    refresh_lock: Mutex<()>,
    build_lock: Mutex<()>,
    scanned: AtomicU64,
    generation: AtomicU64,
    build_id: AtomicU64,
    cancel: Mutex<Arc<AtomicBool>>,
    written_log: AtomicU64,
    written_base: AtomicU64,
    build_ms: AtomicU64,
    /// Folders reported while a scan was running: (shallow, deep).
    deferred: Mutex<(HashSet<String>, HashSet<String>)>,
    log_len_cache: AtomicU64,
}

#[derive(uniffi::Object)]
pub struct IndexHandle {
    inner: Arc<Inner>,
}

fn now_secs() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

impl Inner {
    fn base_path(&self) -> PathBuf {
        self.dir.join("index.base")
    }

    fn log_path(&self) -> PathBuf {
        self.dir.join("index.log")
    }

    fn persists(&self) -> bool {
        self.lock.is_some()
    }

    fn load(&self) {
        if !self.persists() {
            return;
        }
        // a base that panics the loader is as good as a corrupt one: the index is built again
        let loaded = std::panic::catch_unwind(|| persist::load_base(&self.base_path())).ok().flatten();
        let Some(l) = loaded else {
            let _ = std::fs::remove_file(self.base_path());
            let _ = std::fs::remove_file(self.log_path());
            return;
        };
        let mut store = l.store;
        let mut checkpoint = l.checkpoint;
        let journal = match persist::replay(&self.log_path(), l.base_id, &mut store) {
            Some(r) => {
                if let Some(c) = r.checkpoint {
                    checkpoint = checkpoint.max(c);
                }
                Journal::append_to(&self.log_path(), r.valid_len).ok()
            }
            None => Journal::create(&self.log_path(), l.base_id).ok(),
        };
        let base_len = std::fs::metadata(self.base_path()).map(|m| m.len()).unwrap_or(0);
        if let Some(j) = &journal {
            self.log_len_cache.store(j.len, Ordering::Relaxed);
        }
        *self.journal.lock().unwrap() = journal;
        *self.store.write().unwrap() = store;
        let mut m = self.meta.lock().unwrap();
        m.cfg = l.cfg;
        m.phase = 2;
        m.built_at = l.built_at;
        m.checkpoint = checkpoint;
        m.base_id = l.base_id;
        m.base_len = base_len;
        self.generation.fetch_add(1, Ordering::Relaxed);
    }

    fn start_build(self: &Arc<Self>, cfg: Config, checkpoint: u64) {
        let cancel = Arc::new(AtomicBool::new(false));
        {
            let mut c = self.cancel.lock().unwrap();
            c.store(true, Ordering::Relaxed);
            *c = cancel.clone();
        }
        let id = self.build_id.fetch_add(1, Ordering::SeqCst) + 1;
        {
            let mut m = self.meta.lock().unwrap();
            m.cfg = cfg.clone();
            m.phase = 1;
            m.checkpoint = checkpoint;
        }
        self.scanned.store(0, Ordering::Relaxed);
        let this = self.clone();
        std::thread::Builder::new()
            .name("rf-index-build".into())
            .spawn(move || {
                scan::low_priority();
                let t0 = Instant::now();
                let Some(fresh) = scan::build(&cfg, &cancel, &this.scanned) else { return };
                let _g = this.build_lock.lock().unwrap();
                if this.build_id.load(Ordering::SeqCst) != id || cancel.load(Ordering::Relaxed) {
                    return;
                }
                let built_at = now_secs();
                *this.store.write().unwrap() = fresh;
                let saved = if this.persists() {
                    let s = this.store.read().unwrap();
                    persist::save_base(&s, &cfg, built_at, checkpoint, &this.base_path())
                } else {
                    Err(std::io::Error::other("in memory"))
                };
                let mut base_len = 0;
                let mut base_id = 0;
                if let Ok((written, bid)) = saved {
                    this.written_base.fetch_add(written, Ordering::Relaxed);
                    base_id = bid;
                    base_len = written;
                    let j = Journal::create(&this.log_path(), bid).ok();
                    this.log_len_cache.store(j.as_ref().map_or(0, |j| j.len), Ordering::Relaxed);
                    *this.journal.lock().unwrap() = j;
                }
                this.build_ms.store(t0.elapsed().as_millis() as u64, Ordering::Relaxed);
                {
                    let mut m = this.meta.lock().unwrap();
                    m.phase = 2;
                    m.built_at = built_at;
                    m.base_id = base_id;
                    m.base_len = base_len;
                }
                this.generation.fetch_add(1, Ordering::Relaxed);
                drop(_g);
                // what the disk did while it was read
                let (shallow, deep) = std::mem::take(&mut *this.deferred.lock().unwrap());
                let ck = this.meta.lock().unwrap().checkpoint;
                this.refresh_all(shallow.into_iter().collect(), deep.into_iter().collect(), ck);
            })
            .ok();
    }

    fn refresh_all(&self, shallow: Vec<String>, deep: Vec<String>, event_id: u64) {
        let _g = self.refresh_lock.lock().unwrap();
        let cfg = {
            let m = self.meta.lock().unwrap();
            if m.phase != 2 {
                return;
            }
            m.cfg.clone()
        };
        let filter = scan::Filter::new(&cfg);
        let mut changes = Vec::new();
        for p in &shallow {
            self.refresh_path(p, false, &filter, &mut changes);
        }
        for p in &deep {
            // a rescan reported for a folder above the index folders (events are merged upwards) is a rescan of each
            // index folder below it
            let p = if p.len() > 1 { p.trim_end_matches('/') } else { p.as_str() };
            let inside = self.store.read().unwrap().root_for(p).is_some();
            if inside {
                self.refresh_path(p, true, &filter, &mut changes);
            } else {
                let below: Vec<String> = {
                    let s = self.store.read().unwrap();
                    s.root_names().into_iter().filter(|r| p == "/" || r.starts_with(&format!("{p}/"))).collect()
                };
                for r in below {
                    self.refresh_path(&r, true, &filter, &mut changes);
                }
            }
        }
        self.commit(changes, event_id);
    }

    fn refresh_path(&self, path: &str, deep: bool, filter: &scan::Filter, changes: &mut Vec<Change>) {
        let path = if path.len() > 1 { path.trim_end_matches('/') } else { path };
        let (root_name, rest) = {
            let s = self.store.read().unwrap();
            match s.root_for(path) {
                Some((r, rest)) => (s.name_str(r).into_owned(), rest.to_string()),
                None => return,
            }
        };
        if filter.is_inside_skipped(&root_name, path, &rest) {
            return;
        }
        let dev = {
            use std::os::unix::fs::MetadataExt;
            std::fs::metadata(&root_name).map(|m| m.dev()).unwrap_or(0)
        };
        match std::fs::symlink_metadata(path) {
            Err(_) => {
                let mut s = self.store.write().unwrap();
                if let Some(id) = s.lookup(path) {
                    if !s.roots.contains(&id) {
                        changes.push(Change::Remove(path.to_string()));
                        s.remove(id);
                    }
                }
            }
            Ok(md) if md.is_dir() => self.refresh_tree(path, deep, dev, filter, changes),
            Ok(_) => {
                if let Some((parent, _)) = path.rsplit_once('/') {
                    self.refresh_tree(if parent.is_empty() { "/" } else { parent }, false, dev, filter, changes);
                }
            }
        }
    }

    fn refresh_tree(&self, start: &str, deep: bool, dev: u64, filter: &scan::Filter, changes: &mut Vec<Change>) {
        let name = start.rsplit('/').next().unwrap_or("");
        // a folder that is left out is listed by its parent but not read
        if filter.skips_dir(start, name) {
            return;
        }
        // the deepest folder the index knows on the way: a new folder is found by reading its parent
        let start = {
            let s = self.store.read().unwrap();
            match s.deepest(start) {
                Some((id, missing)) if !missing.is_empty() => s.path_of(id),
                Some(_) => start.to_string(),
                None => return,
            }
        };
        let mut stack = vec![start];
        while let Some(p) = stack.pop() {
            if self.stopping.load(Ordering::Relaxed) {
                return;
            }
            let Some(listing) = scan::list_dir(&p) else {
                if !Path::new(&p).exists() {
                    let mut s = self.store.write().unwrap();
                    if let Some(id) = s.lookup(&p) {
                        if !s.roots.contains(&id) {
                            changes.push(Change::Remove(p.clone()));
                            s.remove(id);
                        }
                    }
                }
                continue;
            };
            let next = {
                let mut s = self.store.write().unwrap();
                let Some(id) = s.lookup(&p) else { continue };
                scan::diff_dir(&mut s, id, &p, listing, dev, filter, changes)
            };
            stack.extend(next.new_dirs.into_iter().map(|d| d.1));
            if deep {
                stack.extend(next.known_dirs.into_iter().map(|d| d.1));
            }
        }
    }

    /// Writes what changed to the log, and folds the log into a new base when it has outgrown it.
    fn commit(&self, changes: Vec<Change>, event_id: u64) {
        {
            let mut m = self.meta.lock().unwrap();
            m.checkpoint = m.checkpoint.max(event_id);
        }
        if changes.is_empty() {
            return;
        }
        self.generation.fetch_add(1, Ordering::Relaxed);
        let mut jg = self.journal.lock().unwrap();
        let Some(j) = jg.as_mut() else { return };
        for c in &changes {
            match c {
                Change::Upsert { path, flags, size, mtime } => j.push(Record::Upsert { path, flags: *flags, size: *size, mtime: *mtime }),
                Change::Remove(path) => j.push(Record::Remove { path }),
            }
        }
        if event_id > 0 {
            j.push(Record::Checkpoint(event_id));
        }
        if let Ok(n) = j.flush() {
            self.written_log.fetch_add(n, Ordering::Relaxed);
        }
        let len = j.len;
        self.log_len_cache.store(len, Ordering::Relaxed);
        drop(jg);
        let base_len = self.meta.lock().unwrap().base_len;
        if len > (4 << 20).max(base_len / 4) {
            self.compact_locked();
        }
    }

    /// Writes a new base from memory and starts an empty log. The caller holds `refresh_lock`.
    fn compact_locked(&self) {
        let (cfg, built_at, checkpoint) = {
            let m = self.meta.lock().unwrap();
            if m.phase != 2 {
                return;
            }
            (m.cfg.clone(), m.built_at, m.checkpoint)
        };
        if !self.persists() {
            return;
        }
        let saved = {
            let s = self.store.read().unwrap();
            persist::save_base(&s, &cfg, built_at, checkpoint, &self.base_path())
        };
        let Ok((written, id)) = saved else { return };
        self.written_base.fetch_add(written, Ordering::Relaxed);
        let j = Journal::create(&self.log_path(), id).ok();
        self.log_len_cache.store(j.as_ref().map_or(0, |j| j.len), Ordering::Relaxed);
        *self.journal.lock().unwrap() = j;
        let mut m = self.meta.lock().unwrap();
        m.base_id = id;
        m.base_len = written;
    }
}

#[uniffi::export]
impl IndexHandle {
    /// Opens the index kept in `dir` (what was saved there is loaded; nothing is read from disk yet).
    #[uniffi::constructor]
    pub fn open(dir: String) -> Arc<IndexHandle> {
        let dir = PathBuf::from(dir);
        let _ = std::fs::create_dir_all(&dir);
        let lock = lock_folder(&dir);
        let inner = Arc::new(Inner {
            lock,
            stopping: AtomicBool::new(false),
            dir,
            store: RwLock::new(Store::default()),
            meta: Mutex::new(Meta::default()),
            journal: Mutex::new(None),
            refresh_lock: Mutex::new(()),
            build_lock: Mutex::new(()),
            scanned: AtomicU64::new(0),
            generation: AtomicU64::new(0),
            build_id: AtomicU64::new(0),
            cancel: Mutex::new(Arc::new(AtomicBool::new(false))),
            written_log: AtomicU64::new(0),
            written_base: AtomicU64::new(0),
            build_ms: AtomicU64::new(0),
            deferred: Mutex::new((HashSet::new(), HashSet::new())),
            log_len_cache: AtomicU64::new(0),
        });
        inner.load();
        Arc::new(IndexHandle { inner })
    }

    /// Makes the index cover `cfg`: nothing happens when it already does; otherwise the folders
    /// are read in the background. `event_id` is the file-event id now (changes after it are
    /// reported to `refresh`). Returns whether a scan is running.
    pub fn configure(&self, cfg: IndexConfig, event_id: u64) -> bool {
        let mut want: Config = (&cfg).into();
        want.roots = scan::normalize_roots(&want.roots, &want.excludes);
        {
            let m = self.inner.meta.lock().unwrap();
            if m.cfg == want && m.phase != 0 {
                return m.phase == 1;
            }
        }
        self.inner.start_build(want, event_id);
        true
    }

    /// Reads everything again.
    pub fn rebuild(&self, event_id: u64) {
        let cfg = self.inner.meta.lock().unwrap().cfg.clone();
        if cfg.roots.is_empty() {
            return;
        }
        self.inner.start_build(cfg, event_id);
    }

    /// Folders that changed (`deep`: their subfolders too, as when the system lost events).
    /// `event_id` is the id the changes are current to (0: unknown). Reads the folders from disk,
    /// so call it off the main thread. While a scan is running the folders are kept for after it.
    pub fn refresh(&self, paths: Vec<String>, deep: bool, event_id: u64) {
        {
            let m = self.inner.meta.lock().unwrap();
            if m.phase == 1 {
                let mut d = self.inner.deferred.lock().unwrap();
                if d.0.len() + d.1.len() < 200_000 {
                    for p in paths {
                        if deep { d.1.insert(p) } else { d.0.insert(p) };
                    }
                }
                drop(d);
                drop(m);
                let mut m = self.inner.meta.lock().unwrap();
                m.checkpoint = m.checkpoint.max(event_id);
                return;
            }
            if m.phase != 2 {
                return;
            }
        }
        if deep {
            self.inner.refresh_all(Vec::new(), paths, event_id);
        } else {
            self.inner.refresh_all(paths, Vec::new(), event_id);
        }
    }

    /// Whether the index has finished a scan and holds `path` (inside its folders and not left out).
    pub fn covers(&self, path: String) -> bool {
        let (ready, cfg) = {
            let m = self.inner.meta.lock().unwrap();
            (m.phase == 2, m.cfg.clone())
        };
        if !ready {
            return false;
        }
        let s = self.inner.store.read().unwrap();
        let path = if path.len() > 1 { path.trim_end_matches('/') } else { path.as_str() };
        match s.root_for(path) {
            Some((r, rest)) => !scan::Filter::new(&cfg).is_inside_skipped(&s.name_str(r), path, rest) && s.lookup(path).is_some(),
            None => false,
        }
    }

    pub fn stats(&self) -> IndexStats {
        let m = self.inner.meta.lock().unwrap();
        let (entries, mem) = {
            let s = self.inner.store.read().unwrap();
            (s.live() as u64, s.mem_bytes())
        };
        IndexStats {
            persistent: self.inner.persists(),
            phase: match m.phase {
                0 => "empty",
                1 => "building",
                _ => "ready",
            }
            .into(),
            entries,
            scanned: self.inner.scanned.load(Ordering::Relaxed),
            generation: self.inner.generation.load(Ordering::Relaxed),
            checkpoint: m.checkpoint,
            journal: m.cfg.journal.clone(),
            mem_bytes: mem,
            base_bytes: m.base_len,
            log_bytes: self.inner.log_len_cache.load(Ordering::Relaxed),
            written_log: self.inner.written_log.load(Ordering::Relaxed),
            written_base: self.inner.written_base.load(Ordering::Relaxed),
            build_ms: self.inner.build_ms.load(Ordering::Relaxed),
            built_at: m.built_at,
            roots: m.cfg.roots.clone(),
            excludes: m.cfg.excludes.clone(),
            skip_names: m.cfg.skip_names.clone(),
        }
    }

    /// The bytes the index files take on disk.
    pub fn disk_bytes(&self) -> u64 {
        [self.inner.base_path(), self.inner.log_path()].iter().map(|p| std::fs::metadata(p).map(|m| m.len()).unwrap_or(0)).sum()
    }

    /// Reads a typed search as a query (no index needed).
    pub fn parse(&self, text: String, ctx: IndexParseContext) -> IndexQuery {
        nl::parse(&text, ctx)
    }

    /// Runs a typed search: the text read as plain words or syntax, the options applied. A search that is only
    /// plain words for a kind, a size or a date ("photos", "last month") also lists names that are those words, first.
    pub fn search_text(&self, text: String, ctx: IndexParseContext, opts: IndexSearchOptions) -> IndexAnswer {
        let mut q = nl::parse(&text, ctx);
        apply(&mut q, &opts);
        if q.natural && q.words.is_empty() {
            let plain = IndexQuery {
                words: text.split_whitespace().map(|w| w.trim_matches('"').to_string()).filter(|w| !w.is_empty()).collect(),
                scope: q.scope.clone(),
                subfolders: q.subfolders,
                include_hidden: q.include_hidden,
                case_sensitive: q.case_sensitive,
                ..IndexQuery::default()
            };
            let named = self.run(&plain, 30, opts.fuzzy);
            let mut read = self.run(&q, opts.limit as usize, false);
            let have: HashSet<String> = named.hits.iter().map(|h| h.path.clone()).collect();
            read.hits.retain(|h| !have.contains(&h.path));
            let mut hits = named.hits;
            hits.extend(read.hits);
            hits.truncate(opts.limit as usize);
            return IndexAnswer { hits, total: named.total + read.total, query: q, error: read.error };
        }
        let mut a = self.run(&q, opts.limit as usize, opts.fuzzy);
        a.query = q;
        a
    }

    /// Runs a query as it is.
    pub fn search_query(&self, q: IndexQuery, limit: u32, fuzzy: bool) -> IndexAnswer {
        self.run(&q, limit as usize, fuzzy)
    }

    /// Files changed since `since` (unix seconds), newest first.
    pub fn recent_files(&self, since: i64, limit: u32) -> Vec<IndexHit> {
        let q = IndexQuery { mtime_from: Some(since), only_files: true, subfolders: true, ..IndexQuery::default() };
        self.run(&q, limit as usize, false).hits
    }

    /// Remembers that an item was opened from a result, so it ranks higher next time.
    pub fn record_use(&self, path: String) {
        let _g = self.inner.refresh_lock.lock().unwrap();
        let at = now_secs().clamp(0, u32::MAX as i64) as u32;
        {
            let mut s = self.inner.store.write().unwrap();
            let Some(id) = s.lookup(&path) else { return };
            let e = s.used.entry(id).or_insert((0, 0));
            e.0 = at;
            e.1 = e.1.saturating_add(1);
        }
        if let Some(j) = self.inner.journal.lock().unwrap().as_mut() {
            j.push(Record::Use { path: &path, at });
            if let Ok(n) = j.flush() {
                self.inner.written_log.fetch_add(n, Ordering::Relaxed);
            }
        }
    }

    /// Folds the log into a new base now (it happens by itself when the log is large).
    pub fn compact(&self) {
        let _g = self.inner.refresh_lock.lock().unwrap();
        self.inner.compact_locked();
    }

    /// Forgets everything and deletes the files.
    pub fn clear(&self) {
        self.inner.build_id.fetch_add(1, Ordering::SeqCst);
        self.inner.cancel.lock().unwrap().store(true, Ordering::Relaxed);
        self.inner.stopping.store(true, Ordering::Relaxed);
        let _b = self.inner.build_lock.lock().unwrap();
        let _g = self.inner.refresh_lock.lock().unwrap();
        self.inner.stopping.store(false, Ordering::Relaxed);
        *self.inner.journal.lock().unwrap() = None;
        *self.inner.store.write().unwrap() = Store::default();
        // only the index that owns the folder deletes what is in it
        if self.inner.persists() {
            let _ = std::fs::remove_file(self.inner.base_path());
            let _ = std::fs::remove_file(self.inner.log_path());
        }
        let mut m = self.inner.meta.lock().unwrap();
        *m = Meta::default();
        self.inner.log_len_cache.store(0, Ordering::Relaxed);
        self.inner.generation.fetch_add(1, Ordering::Relaxed);
        *self.inner.deferred.lock().unwrap() = (HashSet::new(), HashSet::new());
    }

    /// Starts looking for files of the same content: files of at least `min_size` that share a size are read.
    pub fn find_duplicates(&self, min_size: u64) -> Arc<IndexDuplicateScan> {
        let groups = {
            let s = self.inner.store.read().unwrap();
            dups::size_groups(&s, min_size)
        };
        IndexDuplicateScan::start(groups)
    }
}

fn apply(q: &mut IndexQuery, o: &IndexSearchOptions) {
    if q.scope.is_none() {
        q.scope = o.scope.clone();
    }
    q.subfolders = o.subfolders;
    q.include_hidden |= o.include_hidden;
    q.case_sensitive |= o.case_sensitive;
    if o.kind.is_some() {
        q.kind = o.kind.clone();
    }
    q.exts.extend(o.exts.iter().cloned());
}

impl IndexHandle {
    fn run(&self, q: &IndexQuery, limit: usize, fuzzy: bool) -> IndexAnswer {
        let empty = |error: Option<&str>| IndexAnswer { hits: Vec::new(), total: 0, query: q.clone(), error: error.map(String::from) };
        if self.inner.meta.lock().unwrap().phase != 2 || (q.is_empty() && q.scope.is_none()) {
            return empty(None);
        }
        let s = self.inner.store.read().unwrap();
        let cq = match query::compile(&s, q, now_secs()) {
            query::Compile::Ok(c) => c,
            query::Compile::BadRegex => return empty(Some("regex")),
            query::Compile::NoScope => return empty(Some("scope")),
        };
        let found = query::run(&s, &cq, limit, fuzzy);
        IndexAnswer { hits: query::hits(&s, &found.rows), total: found.total as u64, query: q.clone(), error: None }
    }
}

/// Makes a tree of `files` empty files under `root` (about `per_dir` in each folder, folders nested ten wide) for
/// measuring the index at size. Returns the rows (files and folders) made.
#[uniffi::export]
pub fn index_generate_tree(root: String, files: u64, per_dir: u32) -> u64 {
    let root = PathBuf::from(root);
    let per_dir = per_dir.max(1) as u64;
    let dirs = files.div_ceil(per_dir);
    let words = ["report", "invoice", "photo", "backup", "notes", "project", "draft", "final", "image", "data"];
    let exts = ["txt", "pdf", "jpg", "md", "docx", "png", "csv", "rs", "swift", "zip"];
    let mut made = 0;
    let mut n = 0u64;
    for d in 0..dirs {
        // folders nested ten wide, three deep: d = a*100 + b*10 + c
        let dir = root.join(format!("g{}", d / 1000)).join(format!("h{}", (d / 100) % 10)).join(format!("i{}", (d / 10) % 10)).join(format!("folder-{d}"));
        if std::fs::create_dir_all(&dir).is_err() {
            continue;
        }
        made += 1;
        for _ in 0..per_dir {
            if n >= files {
                break;
            }
            let name = format!("{}-{}-{n}.{}", words[(n % 10) as usize], words[((n / 10) % 10) as usize], exts[((n / 7) % 10) as usize]);
            if std::fs::File::create(dir.join(name)).is_ok() {
                made += 1;
            }
            n += 1;
        }
    }
    made
}

/// The folders an index is to read: real paths once each, a folder inside another dropped (unless that one leaves it out).
#[uniffi::export]
pub fn index_normalize_roots(roots: Vec<String>, excludes: Vec<String>) -> Vec<String> {
    scan::normalize_roots(&roots, &excludes)
}

/// Reads a typed search as a query, without an index (for showing how it was understood).
#[uniffi::export]
pub fn index_parse(text: String, ctx: IndexParseContext) -> IndexQuery {
    nl::parse(&text, ctx)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    fn scratch(name: &str) -> PathBuf {
        let base = std::env::var("RF_INDEX_TMP").map(PathBuf::from).unwrap_or_else(|_| std::env::temp_dir());
        let d = base.join(format!("rf-index-mod-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d.canonicalize().unwrap()
    }

    fn wait_ready(h: &IndexHandle) {
        for _ in 0..2000 {
            if h.stats().phase == "ready" {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        panic!("index did not become ready");
    }

    fn ctx() -> IndexParseContext {
        IndexParseContext { now: now_secs(), tz_offset: 0, decimal_sizes: true }
    }

    fn opts(scope: Option<String>) -> IndexSearchOptions {
        IndexSearchOptions { scope, subfolders: true, include_hidden: false, case_sensitive: false, limit: 100, fuzzy: true, kind: None, exts: Vec::new() }
    }

    fn find(h: &IndexHandle, text: &str) -> Vec<String> {
        h.search_text(text.into(), ctx(), opts(None)).hits.into_iter().map(|h| h.path.rsplit('/').next().unwrap().to_string()).collect()
    }

    #[test]
    fn build_update_reload_and_log_size() {
        let data = scratch("data");
        let store_dir = scratch("store");
        for p in ["docs/Raport 2024.pdf", "docs/notes.md", "pics/IMG_1.jpg", "pics/sub/IMG_2.jpg"] {
            let f = data.join(p);
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            std::fs::write(&f, vec![1u8; 100]).unwrap();
        }
        let cfg = IndexConfig { roots: vec![data.display().to_string()], excludes: vec![], skip_names: vec![], journal: "j1".into() };
        let h = IndexHandle::open(store_dir.display().to_string());
        assert_eq!(h.stats().phase, "empty");
        assert!(h.configure(cfg.clone(), 5));
        wait_ready(&h);
        assert_eq!(find(&h, "raport"), ["Raport 2024.pdf"]);
        assert_eq!(h.stats().written_base > 0 && h.stats().written_log == 0, true);

        // a change reported for a folder is applied, and costs bytes in the log only
        let base_written = h.stats().written_base;
        std::fs::write(data.join("docs/Raport 2025.pdf"), b"x").unwrap();
        std::fs::rename(data.join("pics/IMG_1.jpg"), data.join("pics/Holiday.jpg")).unwrap();
        std::fs::remove_file(data.join("docs/notes.md")).unwrap();
        let before = h.stats().written_log;
        h.refresh(vec![data.join("docs").display().to_string(), data.join("pics").display().to_string()], false, 9);
        let after = h.stats();
        assert_eq!(find(&h, "raport").len(), 2);
        assert_eq!(find(&h, "holiday"), ["Holiday.jpg"]);
        assert!(find(&h, "notes").is_empty() && find(&h, "img_1").is_empty());
        assert_eq!(after.written_base, base_written, "the base is not rewritten for a change");
        assert!(after.written_log - before > 0 && after.written_log - before < 600, "{}", after.written_log - before);
        assert_eq!(after.checkpoint, 9);

        // a new folder with files in it, reported only by its parent
        std::fs::create_dir_all(data.join("docs/new/deeper")).unwrap();
        std::fs::write(data.join("docs/new/deeper/deep-file.txt"), b"d").unwrap();
        h.refresh(vec![data.join("docs/new/deeper").display().to_string()], false, 10);
        assert_eq!(find(&h, "deep-file"), ["deep-file.txt"]);

        // a use is remembered
        h.record_use(data.join("docs/Raport 2025.pdf").display().to_string());
        assert_eq!(find(&h, "raport")[0], "Raport 2025.pdf");

        // reopened: base plus log give the same answers, and the checkpoint is kept
        drop(h);
        let h2 = IndexHandle::open(store_dir.display().to_string());
        assert_eq!(h2.stats().phase, "ready");
        assert_eq!(h2.stats().checkpoint, 10);
        assert_eq!(find(&h2, "deep-file"), ["deep-file.txt"]);
        assert_eq!(find(&h2, "holiday"), ["Holiday.jpg"]);
        assert!(find(&h2, "notes").is_empty());
        assert_eq!(find(&h2, "raport")[0], "Raport 2025.pdf");
        // the same configuration is not read again; another one is
        assert!(!h2.configure(cfg.clone(), 11));
        let mut other = cfg.clone();
        other.skip_names = vec!["sub".into()];
        assert!(h2.configure(other, 12));
        wait_ready(&h2);
        assert!(find(&h2, "img_2").is_empty() && find(&h2, "sub") == ["sub"], "the folder is listed, what is in it is skipped: {:?}", find(&h2, "img_2"));
        // compaction folds the log
        h2.refresh(vec![data.join("docs").display().to_string()], false, 13);
        h2.compact();
        assert_eq!(h2.stats().log_bytes, 16);
        h2.clear();
        assert_eq!(h2.disk_bytes(), 0);
        let _ = std::fs::remove_dir_all(&data);
        let _ = std::fs::remove_dir_all(&store_dir);
    }

    #[test]
    fn natural_search_end_to_end() {
        let data = scratch("nat");
        let store_dir = scratch("nat-store");
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(90 * 86_400);
        for (p, size) in [("a/Photos", 0usize), ("a/movie.mp4", 3000), ("a/small.mp4", 10), ("a/inv.pdf", 5)] {
            let f = data.join(p);
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            if size > 0 || !p.ends_with("Photos") {
                std::fs::write(&f, vec![0u8; size]).unwrap();
            } else {
                std::fs::create_dir_all(&f).unwrap();
            }
        }
        std::fs::File::options().write(true).open(data.join("a/inv.pdf")).unwrap().set_modified(old).unwrap();
        let cfg = IndexConfig { roots: vec![data.display().to_string()], excludes: vec![], skip_names: vec![], journal: String::new() };
        let h = IndexHandle::open(store_dir.display().to_string());
        h.configure(cfg, 0);
        wait_ready(&h);
        assert_eq!(find(&h, "videos bigger than 1 KB"), ["movie.mp4"]);
        assert_eq!(find(&h, "filmy mniejsze niż 1 KB"), ["small.mp4"]);
        assert_eq!(find(&h, "pdfs from last month").len(), 0);
        assert_eq!(find(&h, "pdf starsze niż 2 miesiące"), ["inv.pdf"]);
        // a plain word that is also a kind finds the folder with that name first
        assert_eq!(find(&h, "photos")[0], "Photos");
        let a = h.search_text("regex:(".into(), ctx(), opts(None));
        assert_eq!(a.error.as_deref(), Some("regex"));
        // the scope
        let in_a = h.search_text("small".into(), ctx(), opts(Some(data.join("a").display().to_string())));
        assert_eq!(in_a.hits.len(), 1, "{:?}", in_a.hits.iter().map(|h| h.path.clone()).collect::<Vec<_>>());
        let missing = h.search_text("small".into(), ctx(), opts(Some("/nope/zzz".into())));
        assert_eq!(missing.error.as_deref(), Some("scope"));
        // duplicates: same size and content
        std::fs::write(data.join("a/copy.mp4"), vec![0u8; 3000]).unwrap();
        std::fs::write(data.join("a/other.bin"), vec![1u8; 3000]).unwrap();
        h.refresh(vec![data.join("a").display().to_string()], false, 0);
        let scan = h.find_duplicates(1000);
        while !scan.is_done() {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let groups = scan.groups();
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].paths.len(), 2, "{:?}", groups[0].paths);
        h.clear();
        let _ = std::fs::remove_dir_all(&data);
        let _ = std::fs::remove_dir_all(&store_dir);
        let _ = std::fs::metadata("/").map(|m| m.dev());
    }

    #[test]
    fn nested_roots_longest_wins_and_normalise() {
        let data = scratch("nest");
        let store_dir = scratch("nest-store");
        for p in ["lib/skipme/in/inner.txt", "lib/keep.txt", "top.txt", "other/o.txt"] {
            let f = data.join(p);
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            std::fs::write(&f, b"x").unwrap();
        }
        let root = data.display().to_string();
        let lib = format!("{root}/lib");
        // the outer root leaves lib out; lib/skipme is read through its own root
        let inner = format!("{root}/lib/skipme");
        assert_eq!(index_normalize_roots(vec![root.clone(), format!("{root}/other"), root.clone(), inner.clone()], vec![lib.clone()]), [root.clone(), inner.clone()]);
        assert_eq!(index_normalize_roots(vec![format!("{root}/other"), root.clone()], vec![]), [root.clone()]);
        assert_eq!(index_normalize_roots(vec!["/".into(), root.clone()], vec![]), ["/"]);
        let cfg = IndexConfig { roots: vec![root.clone(), inner.clone()], excludes: vec![lib.clone()], skip_names: vec![], journal: String::new() };
        let h = IndexHandle::open(store_dir.display().to_string());
        h.configure(cfg, 1);
        wait_ready(&h);
        assert!(find(&h, "inner").len() == 1 && find(&h, "keep").is_empty() && find(&h, "top") == ["top.txt"]);
        // the inner root is kept up to date although the outer one excludes its folder
        assert!(h.covers(inner.clone()));
        std::fs::write(data.join("lib/skipme/in/new-file.txt"), b"y").unwrap();
        std::fs::remove_file(data.join("lib/skipme/in/inner.txt")).unwrap();
        h.refresh(vec![format!("{inner}/in")], false, 2);
        assert_eq!(find(&h, "new-file"), ["new-file.txt"]);
        assert!(find(&h, "inner").is_empty());
        // …and what the outer root excludes outside it is not read
        std::fs::write(data.join("lib/keep2.txt"), b"y").unwrap();
        h.refresh(vec![lib.clone()], false, 3);
        assert!(find(&h, "keep2").is_empty());
        // a rescan reported for a folder above the roots reads each root below it
        std::fs::write(data.join("late.txt"), b"y").unwrap();
        h.refresh(vec![data.parent().unwrap().display().to_string()], true, 4);
        assert_eq!(find(&h, "late"), ["late.txt"]);
        h.clear();
        let _ = std::fs::remove_dir_all(&data);
        let _ = std::fs::remove_dir_all(&store_dir);
    }

    #[test]
    fn a_second_handle_on_a_folder_lives_in_memory_and_leaves_the_files_alone() {
        let data = scratch("lock-data");
        let store_dir = scratch("lock-store");
        std::fs::write(data.join("a.txt"), b"x").unwrap();
        let cfg = IndexConfig { roots: vec![data.display().to_string()], excludes: vec![], skip_names: vec![], journal: String::new() };
        let first = IndexHandle::open(store_dir.display().to_string());
        assert!(first.stats().persistent);
        first.configure(cfg.clone(), 1);
        wait_ready(&first);
        let on_disk = first.disk_bytes();
        assert!(on_disk > 0);
        let second = IndexHandle::open(store_dir.display().to_string());
        assert!(!second.stats().persistent && second.stats().phase == "empty", "it does not read the other's files");
        second.configure(cfg, 1);
        wait_ready(&second);
        std::fs::write(data.join("b.txt"), b"x").unwrap();
        second.refresh(vec![data.display().to_string()], false, 2);
        assert_eq!(find(&second, "b.txt"), ["b.txt"]);
        assert_eq!(second.stats().written_base + second.stats().written_log, 0);
        second.clear();
        assert_eq!(first.disk_bytes(), on_disk, "a clear of the one without the lock deletes nothing");
        first.clear();
        let _ = std::fs::remove_dir_all(&data);
        let _ = std::fs::remove_dir_all(&store_dir);
    }

    #[test]
    fn a_corrupt_base_on_disk_means_a_fresh_index_not_a_crash() {
        let data = scratch("bad-data");
        let store_dir = scratch("bad-store");
        std::fs::write(data.join("a.txt"), b"x").unwrap();
        let cfg = IndexConfig { roots: vec![data.display().to_string()], excludes: vec![], skip_names: vec![], journal: String::new() };
        let h = IndexHandle::open(store_dir.display().to_string());
        h.configure(cfg, 1);
        wait_ready(&h);
        drop(h);
        let base = store_dir.join("index.base");
        let mut bytes = std::fs::read(&base).unwrap();
        let n = bytes.len();
        for b in &mut bytes[n / 2..n - 8] {
            *b = 0xEE;
        }
        std::fs::write(&base, &bytes).unwrap();
        let h2 = IndexHandle::open(store_dir.display().to_string());
        assert_eq!(h2.stats().phase, "empty");
        h2.clear();
        let _ = std::fs::remove_dir_all(&data);
        let _ = std::fs::remove_dir_all(&store_dir);
    }

    /// A scan of real folders: `RF_INDEX_BENCH_ROOTS=/a:/b cargo test --release real_roots -- --nocapture`.
    #[test]
    fn real_roots() {
        let Some(roots) = std::env::var("RF_INDEX_BENCH_ROOTS").ok() else { return };
        let store_dir = scratch("real-store");
        let rss = || -> u64 {
            let out = std::process::Command::new("ps").args(["-o", "rss=", "-p", &std::process::id().to_string()]).output().unwrap();
            String::from_utf8_lossy(&out.stdout).trim().parse::<u64>().unwrap_or(0) * 1024
        };
        let rss0 = rss();
        let h = IndexHandle::open(store_dir.display().to_string());
        let cfg = IndexConfig { roots: roots.split(':').map(String::from).collect(), excludes: vec![], skip_names: vec![], journal: String::new() };
        let t = Instant::now();
        h.configure(cfg, 1);
        wait_ready(&h);
        let st = h.stats();
        println!("real roots {roots}: {} entries in {:?}, mem {} MB ({:.1} MB/100k), rss delta {} MB, base {} MB", st.entries, t.elapsed(), st.mem_bytes >> 20, st.mem_bytes as f64 / 1e6 / (st.entries as f64 / 1e5), rss().saturating_sub(rss0) >> 20, st.base_bytes >> 20);
        h.clear();
        let _ = std::fs::remove_dir_all(&store_dir);
    }

    /// The numbers behind the claims: `RF_INDEX_BENCH=<files> cargo test --release bench -- --nocapture`.
    #[test]
    fn bench() {
        let Some(files) = std::env::var("RF_INDEX_BENCH").ok().and_then(|v| v.parse::<u64>().ok()) else { return };
        let rss = || -> u64 {
            let out = std::process::Command::new("ps").args(["-o", "rss=", "-p", &std::process::id().to_string()]).output().unwrap();
            String::from_utf8_lossy(&out.stdout).trim().parse::<u64>().unwrap_or(0) * 1024
        };
        let data = scratch("bench-data");
        let store_dir = scratch("bench-store");
        let t = Instant::now();
        let made = index_generate_tree(data.display().to_string(), files, 50);
        println!("generated {made} rows in {:?}", t.elapsed());
        let rss0 = rss();
        let h = IndexHandle::open(store_dir.display().to_string());
        let cfg = IndexConfig { roots: vec![data.display().to_string()], excludes: vec![], skip_names: vec![], journal: String::new() };
        let t = Instant::now();
        h.configure(cfg, 1);
        wait_ready(&h);
        let st = h.stats();
        println!("build {:?}, {} entries, mem {} MB ({:.1} MB / 100k), rss delta {} MB, base {} KB", t.elapsed(), st.entries, st.mem_bytes >> 20, st.mem_bytes as f64 / 1e6 / (st.entries as f64 / 1e5), (rss().saturating_sub(rss0)) >> 20, st.base_bytes >> 10);
        for q in ["report", "invoice final", "photo pdf", "xyzq", "pdfs bigger than 1 KB"] {
            let t = Instant::now();
            let a = h.search_text(q.into(), ctx(), opts(None));
            println!("search {q:?}: {} hits in {:?}", a.total, t.elapsed());
        }
        // 1,000 single-file changes, each reported for its folder
        let before = h.stats();
        let dir = data.join("g0/h0/i0/folder-0");
        let t = Instant::now();
        for i in 0..1000 {
            std::fs::write(dir.join(format!("change-{i}.txt")), b"x").unwrap();
            h.refresh(vec![dir.display().to_string()], false, 2 + i);
        }
        let after = h.stats();
        println!(
            "1000 changes in {:?}: log +{} bytes ({} per change), base +{} bytes, log file {} bytes",
            t.elapsed(),
            after.written_log - before.written_log,
            (after.written_log - before.written_log) / 1000,
            after.written_base - before.written_base,
            after.log_bytes
        );
        // reload
        drop(h);
        let t = Instant::now();
        let h2 = IndexHandle::open(store_dir.display().to_string());
        println!("reload {:?}, {} entries", t.elapsed(), h2.stats().entries);
        h2.clear();
        let _ = std::fs::remove_dir_all(&data);
        let _ = std::fs::remove_dir_all(&store_dir);
        let _ = std::fs::metadata("/").map(|m| m.dev());
    }
}
