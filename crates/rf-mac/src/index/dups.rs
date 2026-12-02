//! Files with the same content: the index knows every size, so only files that share one are read.
//! Their first 64 KB split a size group cheaply; what still shares it is read whole and hashed.

use std::collections::HashMap;
use std::collections::hash_map::DefaultHasher;
use std::hash::Hasher;
use std::io::Read;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use rayon::prelude::*;

use super::store::{DIR, HIDDEN, Store};

#[derive(Clone, Debug, uniffi::Record)]
pub struct IndexDupGroup {
    /// Size of each file.
    pub size: u64,
    pub paths: Vec<String>,
}

/// Files of at least `min` bytes that share their size with another, grouped (biggest first).
pub fn size_groups(s: &Store, min: u64) -> Vec<(u64, Vec<String>)> {
    let mut by_size: HashMap<u64, Vec<u32>> = HashMap::new();
    for id in 0..s.len_slots() {
        let fl = s.flags[id];
        if fl & (store_dead()) != 0 || fl & DIR != 0 || fl & HIDDEN != 0 || s.parent[id] == super::store::NONE || s.size[id] < min.max(1) {
            continue;
        }
        by_size.entry(s.size[id]).or_default().push(id as u32);
    }
    // a path once only (folders indexed twice, or inside one another, list a file twice)
    let mut groups: Vec<(u64, Vec<String>)> = by_size
        .into_iter()
        .filter(|(_, v)| v.len() > 1)
        .filter_map(|(size, v)| {
            let mut paths: Vec<String> = v.into_iter().map(|id| s.path_of(id)).collect();
            paths.sort();
            paths.dedup();
            (paths.len() > 1).then_some((size, paths))
        })
        .collect();
    groups.sort_by(|a, b| (b.0 * b.1.len() as u64).cmp(&(a.0 * a.1.len() as u64)).then(a.0.cmp(&b.0)));
    groups
}

#[cfg(test)]
mod tests {
    use super::super::store::{Item, Store};
    use super::*;

    #[test]
    fn a_path_listed_twice_is_one_file() {
        let mut s = Store::default();
        // two roots over one tree (a folder indexed twice) give the same path twice
        let a = s.add_root("/r");
        let b = s.add_root("/r");
        for root in [a, b] {
            s.insert(root, &Item { name: "big.bin".into(), flags: 0, size: 5000, mtime: 1 });
        }
        assert!(size_groups(&s, 1000).is_empty());
        s.insert(a, &Item { name: "twin.bin".into(), flags: 0, size: 5000, mtime: 1 });
        let g = size_groups(&s, 1000);
        assert_eq!(g.len(), 1);
        assert_eq!(g[0].1, ["/r/big.bin", "/r/twin.bin"]);
    }
}

fn store_dead() -> u8 {
    super::store::DEAD
}

fn hash_file(path: &str, head_only: bool, cancel: &AtomicBool, bytes: &AtomicU64) -> Option<u64> {
    let mut f = std::fs::File::open(path).ok()?;
    let mut h = DefaultHasher::new();
    let mut buf = vec![0u8; if head_only { 64 << 10 } else { 1 << 20 }];
    loop {
        if cancel.load(Ordering::Relaxed) {
            return None;
        }
        let n = f.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        h.write(&buf[..n]);
        bytes.fetch_add(n as u64, Ordering::Relaxed);
        if head_only {
            break;
        }
    }
    Some(h.finish())
}

#[derive(uniffi::Object)]
pub struct IndexDuplicateScan {
    groups: Arc<Mutex<Vec<IndexDupGroup>>>,
    done: Arc<AtomicBool>,
    cancelled: Arc<AtomicBool>,
    files_total: u64,
    files_done: Arc<AtomicU64>,
    bytes: Arc<AtomicU64>,
}

impl IndexDuplicateScan {
    pub fn start(candidates: Vec<(u64, Vec<String>)>) -> Arc<IndexDuplicateScan> {
        let scan = Arc::new(IndexDuplicateScan {
            groups: Arc::new(Mutex::new(Vec::new())),
            done: Arc::new(AtomicBool::new(false)),
            cancelled: Arc::new(AtomicBool::new(false)),
            files_total: candidates.iter().map(|g| g.1.len() as u64).sum(),
            files_done: Arc::new(AtomicU64::new(0)),
            bytes: Arc::new(AtomicU64::new(0)),
        });
        let (groups, done, cancelled, files_done, bytes) = (scan.groups.clone(), scan.done.clone(), scan.cancelled.clone(), scan.files_done.clone(), scan.bytes.clone());
        std::thread::Builder::new()
            .name("rf-duplicates".into())
            .spawn(move || {
                super::scan::low_priority();
                // a pool of its own: reads that wait on the disk must not hold up the searches, which use rayon's global pool
                let Ok(pool) = rayon::ThreadPoolBuilder::new().num_threads(3).thread_name(|i| format!("rf-dup-{i}")).build() else {
                    done.store(true, Ordering::Release);
                    return;
                };
                pool.install(|| candidates.par_iter().for_each(|(size, paths)| {
                    let split = |paths: &[String], head_only: bool| -> Vec<Vec<String>> {
                        let hashed: Vec<(Option<u64>, &String)> = paths.par_iter().map(|p| (hash_file(p, head_only, &cancelled, &bytes), p)).collect();
                        let mut m: HashMap<u64, Vec<String>> = HashMap::new();
                        for (h, p) in hashed {
                            if let Some(h) = h {
                                m.entry(h).or_default().push(p.clone());
                            }
                        }
                        m.into_values().filter(|v| v.len() > 1).collect()
                    };
                    for same_head in split(paths, true) {
                        for mut same in split(&same_head, false) {
                            same.sort();
                            groups.lock().unwrap().push(IndexDupGroup { size: *size, paths: same });
                        }
                    }
                    files_done.fetch_add(paths.len() as u64, Ordering::Relaxed);
                }));
                groups.lock().unwrap().sort_by(|a, b| (b.size * b.paths.len() as u64).cmp(&(a.size * a.paths.len() as u64)));
                done.store(true, Ordering::Release);
            })
            .ok();
        scan
    }
}

#[uniffi::export]
impl IndexDuplicateScan {
    pub fn is_done(&self) -> bool {
        self.done.load(Ordering::Acquire)
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }

    /// The groups confirmed so far (biggest first once done).
    pub fn groups(&self) -> Vec<IndexDupGroup> {
        let mut g = self.groups.lock().unwrap().clone();
        g.sort_by(|a, b| (b.size * b.paths.len() as u64).cmp(&(a.size * a.paths.len() as u64)));
        g
    }

    /// Files looked at, of the files to look at.
    pub fn progress(&self) -> Vec<u64> {
        vec![self.files_done.load(Ordering::Relaxed), self.files_total]
    }
}
