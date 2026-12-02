//! Reading folders into the index: the first full scan (many folders at once on background
//! threads, one thread putting the results in the store) and the comparison of one folder with
//! what the index holds, which is how a change reported for a folder is applied.

use std::collections::{HashMap, HashSet, VecDeque};
use std::os::unix::fs::MetadataExt;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, mpsc};

use super::persist::Config;
use super::store::{DIR, Item, PACKAGE, SYMLINK, Store, is_package_name};

unsafe extern "C" {
    fn pthread_set_qos_class_self_np(qos: u32, relative: i32) -> i32;
}

/// Background work that does not compete with the app's windows.
pub fn low_priority() {
    // QOS_CLASS_UTILITY
    unsafe {
        pthread_set_qos_class_self_np(0x11, 0);
    }
}

/// What is left out: folders by path (and everything inside), folders by name anywhere.
pub struct Filter {
    excludes: Vec<String>,
    skip_names: HashSet<String>,
}

impl Filter {
    pub fn new(cfg: &Config) -> Filter {
        Filter {
            excludes: cfg.excludes.iter().map(|e| e.trim_end_matches('/').to_string()).filter(|e| !e.is_empty()).collect(),
            skip_names: cfg.skip_names.iter().cloned().collect(),
        }
    }

    /// Whether a folder is listed as an item but not read.
    pub fn skips_dir(&self, path: &str, name: &str) -> bool {
        self.skip_names.contains(name) || self.excludes.iter().any(|e| e == path)
    }

    /// Whether `path` is an excluded folder or inside one.
    pub fn in_excluded(&self, path: &str) -> bool {
        self.excludes.iter().any(|e| path == e || (path.len() > e.len() && path.starts_with(e.as_str()) && path.as_bytes()[e.len()] == b'/'))
    }

    /// Whether a change at `path` is inside what is left out (a path under an excluded folder, or
    /// with a skipped folder on the way). `rest` is the path below its root.
    /// `root` is the index folder that holds the path: an excluded folder outside it (the exclusion of an outer
    /// root) does not apply inside it.
    pub fn is_inside_skipped(&self, root: &str, path: &str, rest: &str) -> bool {
        let root = root.trim_end_matches('/');
        if self.excludes.iter().any(|e| {
            path.len() > e.len() && path.starts_with(e.as_str()) && path.as_bytes()[e.len()] == b'/' && e.len() > root.len() && e.starts_with(root)
        }) {
            return true;
        }
        let mut comps = rest.split('/').filter(|c| !c.is_empty()).peekable();
        while let Some(c) = comps.next() {
            // the last part is the item itself (a skipped folder is listed, not read)
            if comps.peek().is_some() && self.skip_names.contains(c) {
                return true;
            }
        }
        false
    }
}

/// Names macOS keeps in every folder; never worth finding.
fn noise(name: &str) -> bool {
    name == ".DS_Store" || name == ".localized" || name == ".fseventsd" || name == ".Spotlight-V100"
}

#[derive(Clone, Debug)]
pub struct Listed {
    pub name: String,
    pub flags: u8,
    pub size: u64,
    pub mtime: u32,
    pub dev: u64,
}

impl Listed {
    fn item(&self) -> Item {
        Item { name: self.name.clone(), flags: self.flags, size: self.size, mtime: self.mtime }
    }

    /// A real folder to read into: not a link, not an app, not another disk.
    fn descend(&self, root_dev: u64, dir_path: &str, filter: &Filter) -> bool {
        self.flags & DIR != 0 && self.flags & (SYMLINK | PACKAGE) == 0 && self.dev == root_dev && !filter.skips_dir(&format!("{}/{}", dir_path.trim_end_matches('/'), self.name), &self.name)
    }
}

pub fn list_dir(path: &str) -> Option<Vec<Listed>> {
    let rd = std::fs::read_dir(path).ok()?;
    let mut out = Vec::new();
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if noise(&name) {
            continue;
        }
        let Ok(md) = e.metadata() else { continue };
        let ft = md.file_type();
        let mut flags = 0;
        if ft.is_dir() {
            flags |= DIR;
            if is_package_name(&name) {
                flags |= PACKAGE;
            }
        } else if ft.is_symlink() {
            flags |= SYMLINK;
        }
        let mtime = md.mtime().clamp(0, u32::MAX as i64) as u32;
        out.push(Listed { name, flags, size: if flags & DIR != 0 { 0 } else { md.len() }, mtime, dev: md.dev() });
    }
    Some(out)
}

/// A change to what the index holds, as the log records it.
pub enum Change {
    Upsert { path: String, flags: u8, size: u64, mtime: u32 },
    Remove(String),
}

/// The roots to index: real folders, once each; a root that lies inside another is dropped unless the other leaves the
/// area out (an excluded folder, which is then read through the inner root). Order is kept.
pub fn normalize_roots(roots: &[String], excludes: &[String]) -> Vec<String> {
    let f = Filter { excludes: excludes.iter().map(|e| e.trim_end_matches('/').to_string()).filter(|e| !e.is_empty()).collect(), skip_names: HashSet::new() };
    let clean: Vec<String> = {
        let mut seen = Vec::new();
        for r in roots {
            let r = if r.len() > 1 { r.trim_end_matches('/').to_string() } else { r.clone() };
            if !r.is_empty() && !seen.contains(&r) {
                seen.push(r);
            }
        }
        seen
    };
    clean
        .iter()
        .filter(|r| {
            !clean.iter().any(|o| {
                o != *r && (o == "/" || r.starts_with(&format!("{o}/"))) && !f.in_excluded(r)
            })
        })
        .cloned()
        .collect()
}

fn child_path(dir: &str, name: &str) -> String {
    if dir.ends_with('/') { format!("{dir}{name}") } else { format!("{dir}/{name}") }
}

/// Folders a comparison found that are to be read next.
#[derive(Default)]
pub struct Next {
    /// Folders new to the index (nothing of them is held yet).
    pub new_dirs: Vec<(u32, String)>,
    /// Folders the index already held (for a deep refresh).
    pub known_dirs: Vec<(u32, String)>,
}

/// Makes the children of `dir` what `listing` says: new ones added, gone ones (and what is in them)
/// removed, changed ones updated.
pub fn diff_dir(store: &mut Store, dir: u32, dir_path: &str, listing: Vec<Listed>, root_dev: u64, filter: &Filter, changes: &mut Vec<Change>) -> Next {
    let mut next = Next::default();
    let mut by_name: HashMap<String, Listed> = listing.into_iter().map(|l| (l.name.clone(), l)).collect();
    let mut kept = Vec::new();
    let mut gone = Vec::new();
    for id in store.children(dir) {
        let name = store.name_str(id).into_owned();
        match by_name.remove(&name) {
            Some(l) => {
                let was_dir = store.flags[id as usize] & DIR != 0;
                if was_dir != (l.flags & DIR != 0) {
                    gone.push(id);
                    by_name.insert(name, l);
                    continue;
                }
                if l.flags & DIR != 0 {
                    // a folder's own date moves with what is in it; the log does not carry it
                    store.set_meta(id, 0, l.mtime);
                    if l.descend(root_dev, dir_path, filter) {
                        next.known_dirs.push((id, child_path(dir_path, &name)));
                    }
                } else if store.size[id as usize] != l.size || store.mtime[id as usize] != l.mtime {
                    store.set_meta(id, l.size, l.mtime);
                    changes.push(Change::Upsert { path: child_path(dir_path, &name), flags: l.flags, size: l.size, mtime: l.mtime });
                }
                kept.push(id);
            }
            None => gone.push(id),
        }
    }
    if !gone.is_empty() {
        for &id in &gone {
            changes.push(Change::Remove(child_path(dir_path, &store.name_str(id))));
        }
        store.relink(dir, &kept);
        for id in gone {
            store.kill_subtree(id);
        }
    }
    for (name, l) in by_name {
        let id = store.insert(dir, &l.item());
        let path = child_path(dir_path, &name);
        changes.push(Change::Upsert { path: path.clone(), flags: l.flags, size: l.size, mtime: l.mtime });
        if l.descend(root_dev, dir_path, filter) {
            next.new_dirs.push((id, path));
        }
    }
    next
}

struct Task {
    id: u32,
    path: String,
    dev: u64,
}

struct Queue {
    q: Mutex<(VecDeque<Task>, bool)>,
    cv: Condvar,
}

/// Reads every root into a new store. `None` when cancelled. `progress` counts the rows added.
pub fn build(cfg: &Config, cancel: &AtomicBool, progress: &AtomicU64) -> Option<Store> {
    let filter = Filter::new(cfg);
    let mut store = Store::default();
    let queue = Queue { q: Mutex::new((VecDeque::new(), false)), cv: Condvar::new() };
    let pending = AtomicUsize::new(0);
    for root in &cfg.roots {
        let root = if root.len() > 1 { root.trim_end_matches('/') } else { root.as_str() };
        let Ok(md) = std::fs::metadata(root) else { continue };
        if !md.is_dir() {
            continue;
        }
        let id = store.add_root(root);
        queue.q.lock().unwrap().0.push_back(Task { id, path: root.to_string(), dev: md.dev() });
        pending.fetch_add(1, Ordering::SeqCst);
    }
    if pending.load(Ordering::SeqCst) == 0 {
        return Some(store);
    }
    let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).clamp(2, 8);
    let (tx, rx) = mpsc::channel::<(Task, Option<Vec<Listed>>)>();
    std::thread::scope(|scope| {
        for _ in 0..workers {
            let tx = tx.clone();
            let queue = &queue;
            scope.spawn(move || {
                low_priority();
                loop {
                    let task = {
                        let mut g = queue.q.lock().unwrap();
                        loop {
                            if g.1 {
                                return;
                            }
                            if let Some(t) = g.0.pop_front() {
                                break t;
                            }
                            g = queue.cv.wait(g).unwrap();
                        }
                    };
                    let listing = if cancel.load(Ordering::Relaxed) { None } else { list_dir(&task.path) };
                    if tx.send((task, listing)).is_err() {
                        return;
                    }
                }
            });
        }
        drop(tx);
        while let Ok((task, listing)) = rx.recv() {
            if let Some(listing) = listing {
                let mut children = Vec::new();
                for l in &listing {
                    let id = store.insert(task.id, &l.item());
                    if l.descend(task.dev, &task.path, &filter) {
                        children.push(Task { id, path: child_path(&task.path, &l.name), dev: task.dev });
                    }
                }
                progress.store(store.live() as u64, Ordering::Relaxed);
                if !children.is_empty() && !cancel.load(Ordering::Relaxed) {
                    pending.fetch_add(children.len(), Ordering::SeqCst);
                    let mut g = queue.q.lock().unwrap();
                    g.0.extend(children);
                    drop(g);
                    queue.cv.notify_all();
                }
            }
            if pending.fetch_sub(1, Ordering::SeqCst) == 1 {
                break;
            }
        }
        queue.q.lock().unwrap().1 = true;
        queue.cv.notify_all();
    });
    if cancel.load(Ordering::Relaxed) {
        return None;
    }
    store.shrink();
    Some(store)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("rf-index-scan-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d.canonicalize().unwrap()
    }

    #[test]
    fn builds_with_skips_and_diffs_a_folder() {
        let d = scratch("build");
        for p in ["a/b/c.txt", "a/x.md", "node_modules/p/i.js", "Foo.app/Contents/m", "ex/inner/f", ".hid/h"] {
            let f = d.join(p);
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            std::fs::write(&f, b"hello").unwrap();
        }
        let root = d.display().to_string();
        let cfg = Config { roots: vec![root.clone()], excludes: vec![format!("{root}/ex")], skip_names: vec!["node_modules".into()], journal: String::new() };
        let s = build(&cfg, &AtomicBool::new(false), &AtomicU64::new(0)).unwrap();
        assert!(s.lookup(&format!("{root}/a/b/c.txt")).is_some());
        // listed, not read
        assert!(s.lookup(&format!("{root}/node_modules")).is_some() && s.lookup(&format!("{root}/node_modules/p")).is_none());
        assert!(s.lookup(&format!("{root}/Foo.app")).is_some() && s.lookup(&format!("{root}/Foo.app/Contents")).is_none());
        assert!(s.lookup(&format!("{root}/ex")).is_some() && s.lookup(&format!("{root}/ex/inner")).is_none());
        assert!(s.lookup(&format!("{root}/.hid/h")).is_some());
        let f = Filter::new(&cfg);
        assert!(f.is_inside_skipped(&root, &format!("{root}/ex/inner"), "ex/inner"));
        assert!(f.is_inside_skipped(&root, &format!("{root}/node_modules/p"), "node_modules/p"));
        assert!(!f.is_inside_skipped(&root, &format!("{root}/node_modules"), "node_modules"));
        assert!(!f.is_inside_skipped(&root, &format!("{root}/a"), "a"));
        // another root's exclusion does not apply inside a root that lies below it
        assert!(!f.is_inside_skipped(&format!("{root}/ex/inner"), &format!("{root}/ex/inner/x"), "x"));

        // a folder compared with the disk: one new, one gone, one changed
        let mut s = s;
        std::fs::write(d.join("a/new.txt"), b"1234567").unwrap();
        std::fs::remove_file(d.join("a/x.md")).unwrap();
        std::fs::remove_dir_all(d.join("a/b")).unwrap();
        std::fs::write(d.join("a/b"), b"now a file").unwrap();
        let a = s.lookup(&format!("{root}/a")).unwrap();
        let dev = std::fs::metadata(&d).unwrap().dev();
        let mut changes = Vec::new();
        let next = diff_dir(&mut s, a, &format!("{root}/a"), list_dir(&format!("{root}/a")).unwrap(), dev, &f, &mut changes);
        assert!(next.new_dirs.is_empty());
        assert!(s.lookup(&format!("{root}/a/new.txt")).is_some() && s.lookup(&format!("{root}/a/x.md")).is_none());
        assert!(s.lookup(&format!("{root}/a/b/c.txt")).is_none());
        let b = s.lookup(&format!("{root}/a/b")).unwrap();
        assert_eq!(s.flags[b as usize] & DIR, 0);
        // x.md removed, b (folder) removed and b (file) added, new.txt added
        assert_eq!(changes.len(), 4, "{}", changes.len());
        let _ = std::fs::remove_dir_all(&d);
    }
}
