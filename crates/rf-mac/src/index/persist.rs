//! The index on disk: a base file (the columns, written when a scan finishes and when the log has
//! grown past a fraction of it) and an append-only log of changes since. A change appends a record of
//! a few dozen bytes; nothing already written is rewritten, so the bytes written by an update
//! follow what changed, not how big the index is.

use std::fs::{File, OpenOptions};
use std::io::{self, BufWriter, Write};
use std::path::Path;

use super::store::{self, DEAD, DIR, Item, PACKAGE, Store, SYMLINK};

const BASE_MAGIC: &[u8; 8] = b"RFIXB002";
const LOG_MAGIC: &[u8; 8] = b"RFIXL002";
const LOG_HEADER: usize = 16;
const KEEP_FLAGS: u8 = DIR | SYMLINK | PACKAGE;

/// What the index covers; a base made for another configuration is thrown away.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Config {
    pub roots: Vec<String>,
    pub excludes: Vec<String>,
    pub skip_names: Vec<String>,
    /// Identifies the file-event journal the checkpoint belongs to (see the Swift watcher).
    pub journal: String,
}

pub struct Loaded {
    pub store: Store,
    pub cfg: Config,
    pub built_at: i64,
    pub checkpoint: u64,
    pub base_id: u64,
}

// MARK: byte helpers

fn put_varint(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        out.push((v as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn put_str(out: &mut Vec<u8>, s: &str) {
    put_varint(out, s.len() as u64);
    out.extend_from_slice(s.as_bytes());
}

struct Cursor<'a> {
    b: &'a [u8],
    i: usize,
}

impl<'a> Cursor<'a> {
    fn varint(&mut self) -> Option<u64> {
        let mut v = 0u64;
        let mut shift = 0;
        loop {
            let b = *self.b.get(self.i)?;
            self.i += 1;
            v |= ((b & 0x7F) as u64) << shift;
            if b & 0x80 == 0 {
                return Some(v);
            }
            shift += 7;
            if shift > 63 {
                return None;
            }
        }
    }

    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let s = self.b.get(self.i..self.i.checked_add(n)?)?;
        self.i += n;
        Some(s)
    }

    fn str(&mut self) -> Option<String> {
        let n = self.varint()? as usize;
        Some(String::from_utf8_lossy(self.take(n)?).into_owned())
    }

    fn u8(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }

    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }

    fn u64(&mut self) -> Option<u64> {
        Some(u64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
}

fn crc32(data: &[u8]) -> u32 {
    let mut c = !0u32;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 };
        }
    }
    !c
}

fn put_list(out: &mut Vec<u8>, l: &[String]) {
    put_varint(out, l.len() as u64);
    for s in l {
        put_str(out, s);
    }
}

fn get_list(c: &mut Cursor) -> Option<Vec<String>> {
    let n = c.varint()? as usize;
    if n > 10_000 {
        return None;
    }
    (0..n).map(|_| c.str()).collect()
}

// MARK: base

fn write_u32s(w: &mut impl Write, v: &[u32]) -> io::Result<u64> {
    let mut buf = Vec::with_capacity(v.len().min(1 << 16) * 4);
    for chunk in v.chunks(1 << 16) {
        buf.clear();
        for x in chunk {
            buf.extend_from_slice(&x.to_le_bytes());
        }
        w.write_all(&buf)?;
    }
    Ok(v.len() as u64 * 4)
}

/// Writes the whole store (live rows only, renumbered) to `path` through a temporary file.
/// Returns the bytes written and the id of the new base.
pub fn save_base(store: &Store, cfg: &Config, built_at: i64, checkpoint: u64, path: &Path) -> io::Result<(u64, u64)> {
    let base_id = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(1) | 1;
    // live rows in slot order, and where each goes
    let n = store.len_slots();
    let mut remap = vec![store::NONE; n];
    let mut count = 0u32;
    for i in 0..n {
        if store.flags[i] & DEAD == 0 {
            remap[i] = count;
            count += 1;
        }
    }
    let map = |x: u32| if x == store::NONE { x } else { remap[x as usize] };
    // named by the process: two apps on one folder never write into each other's temporary file
    let tmp = path.with_extension(format!("base.tmp.{}", std::process::id()));
    let mut w = BufWriter::with_capacity(1 << 20, File::create(&tmp)?);
    let mut head = Vec::new();
    head.extend_from_slice(BASE_MAGIC);
    head.extend_from_slice(&base_id.to_le_bytes());
    put_list(&mut head, &cfg.roots);
    put_list(&mut head, &cfg.excludes);
    put_list(&mut head, &cfg.skip_names);
    put_str(&mut head, &cfg.journal);
    head.extend_from_slice(&built_at.to_le_bytes());
    head.extend_from_slice(&checkpoint.to_le_bytes());
    head.extend_from_slice(&count.to_le_bytes());
    let mut names_len = 0u64;
    for i in 0..n {
        if store.flags[i] & DEAD == 0 {
            names_len += store.nlen[i] as u64;
        }
    }
    head.extend_from_slice(&(names_len as u32).to_le_bytes());
    w.write_all(&head)?;
    let mut written = head.len() as u64;
    // names in the new order, with their offsets
    let mut offs: Vec<u32> = Vec::with_capacity(count as usize);
    let mut buf = Vec::with_capacity(1 << 20);
    let mut at = 0u32;
    for i in 0..n {
        if store.flags[i] & DEAD != 0 {
            continue;
        }
        offs.push(at);
        let nm = store.name(i as u32);
        buf.extend_from_slice(nm);
        at += nm.len() as u32;
        if buf.len() > 1 << 20 {
            w.write_all(&buf)?;
            buf.clear();
        }
    }
    w.write_all(&buf)?;
    written += names_len;
    written += write_u32s(&mut w, &offs)?;
    let live = |v: &Vec<u32>| -> Vec<u32> { (0..n).filter(|&i| store.flags[i] & DEAD == 0).map(|i| v[i]).collect() };
    let nl: Vec<u8> = (0..n).filter(|&i| store.flags[i] & DEAD == 0).flat_map(|i| store.nlen[i].to_le_bytes()).collect();
    w.write_all(&nl)?;
    written += nl.len() as u64;
    let fl: Vec<u8> = (0..n).filter(|&i| store.flags[i] & DEAD == 0).map(|i| store.flags[i]).collect();
    w.write_all(&fl)?;
    written += fl.len() as u64;
    written += write_u32s(&mut w, &live(&store.parent).into_iter().map(map).collect::<Vec<_>>())?;
    written += write_u32s(&mut w, &live(&store.first_child).into_iter().map(map).collect::<Vec<_>>())?;
    written += write_u32s(&mut w, &live(&store.next_sib).into_iter().map(map).collect::<Vec<_>>())?;
    written += write_u32s(&mut w, &live(&store.mtime))?;
    let sz: Vec<u8> = (0..n).filter(|&i| store.flags[i] & DEAD == 0).flat_map(|i| store.size[i].to_le_bytes()).collect();
    w.write_all(&sz)?;
    written += sz.len() as u64;
    let mut tail = Vec::new();
    put_varint(&mut tail, store.roots.len() as u64);
    for &r in &store.roots {
        tail.extend_from_slice(&map(r).to_le_bytes());
    }
    put_varint(&mut tail, store.used.len() as u64);
    for (&id, &(ts, cnt)) in &store.used {
        tail.extend_from_slice(&map(id).to_le_bytes());
        tail.extend_from_slice(&ts.to_le_bytes());
        tail.extend_from_slice(&cnt.to_le_bytes());
    }
    w.write_all(&tail)?;
    written += tail.len() as u64;
    let crc_tail = crc32(&tail).to_le_bytes();
    w.write_all(&crc_tail)?;
    written += 4;
    w.flush()?;
    w.get_ref().sync_all().ok();
    drop(w);
    std::fs::rename(&tmp, path)?;
    Ok((written, base_id))
}

pub fn load_base(path: &Path) -> Option<Loaded> {
    let data = std::fs::read(path).ok()?;
    let mut c = Cursor { b: &data, i: 0 };
    if c.take(8)? != BASE_MAGIC {
        return None;
    }
    let base_id = c.u64()?;
    let cfg = Config { roots: get_list(&mut c)?, excludes: get_list(&mut c)?, skip_names: get_list(&mut c)?, journal: c.str()? };
    let built_at = c.u64()? as i64;
    let checkpoint = c.u64()?;
    let count = c.u32()? as usize;
    let names_len = c.u32()? as usize;
    let mut s = Store::default();
    s.names = c.take(names_len)?.to_vec();
    let u32s = |c: &mut Cursor, n: usize| -> Option<Vec<u32>> { Some(c.take(n * 4)?.chunks_exact(4).map(|b| u32::from_le_bytes(b.try_into().unwrap())).collect()) };
    s.off = u32s(&mut c, count)?;
    s.nlen = c.take(count * 2)?.chunks_exact(2).map(|b| u16::from_le_bytes(b.try_into().unwrap())).collect();
    s.flags = c.take(count)?.to_vec();
    s.parent = u32s(&mut c, count)?;
    s.first_child = u32s(&mut c, count)?;
    s.next_sib = u32s(&mut c, count)?;
    s.mtime = u32s(&mut c, count)?;
    s.size = c.take(count * 8)?.chunks_exact(8).map(|b| u64::from_le_bytes(b.try_into().unwrap())).collect();
    let tail_start = c.i;
    let nroots = c.varint()? as usize;
    for _ in 0..nroots {
        s.roots.push(c.u32()?);
    }
    let nused = c.varint()? as usize;
    for _ in 0..nused {
        let id = c.u32()?;
        let ts = c.u32()?;
        let cnt = u16::from_le_bytes(c.take(2)?.try_into().ok()?);
        s.used.insert(id, (ts, cnt));
    }
    let tail_end = c.i;
    if crc32(&data[tail_start..tail_end]) != c.u32()? {
        return None;
    }
    if !validate(&s, count) || s.used.keys().any(|&id| id as usize >= count) {
        return None;
    }
    s.finish_load();
    Some(Loaded { store: s, cfg, built_at, checkpoint, base_id })
}

/// Whether the columns of a loaded base hang together: names inside the arena, links inside the rows, every row's
/// parent chain ending at a root (no cycles), every child list a plain chain whose members name its folder as parent.
/// A file that is not one this code wrote (or was cut or overwritten) is refused here, not trusted until it panics.
fn validate(s: &Store, count: usize) -> bool {
    let bad = |x: u32| x != store::NONE && x as usize >= count;
    if s.roots.is_empty() && count > 0 {
        return false;
    }
    for i in 0..count {
        let end = s.off[i] as usize + s.nlen[i] as usize;
        if end > s.names.len() || s.flags[i] & DEAD != 0 || bad(s.parent[i]) || bad(s.first_child[i]) || bad(s.next_sib[i]) {
            return false;
        }
    }
    let mut is_root = vec![false; count];
    for &r in &s.roots {
        if r == store::NONE || r as usize >= count || s.parent[r as usize] != store::NONE || is_root[r as usize] {
            return false;
        }
        is_root[r as usize] = true;
    }
    // child lists: each row appears in exactly one, under the parent it names
    let mut listed = vec![false; count];
    for d in 0..count {
        let mut c = s.first_child[d];
        while c != store::NONE {
            let ci = c as usize;
            if listed[ci] || s.parent[ci] != d as u32 || is_root[ci] {
                return false;
            }
            listed[ci] = true;
            c = s.next_sib[ci];
        }
    }
    for i in 0..count {
        if is_root[i] {
            if s.next_sib[i] != store::NONE {
                return false;
            }
        } else if !listed[i] {
            return false;
        }
    }
    // parent chains: 0 unknown, 1 on the way, 2 reaches a root
    let mut state = vec![0u8; count];
    let mut path: Vec<usize> = Vec::new();
    for i in 0..count {
        let mut cur = i;
        path.clear();
        loop {
            match state[cur] {
                2 => break,
                1 => return false,
                _ => {}
            }
            state[cur] = 1;
            path.push(cur);
            let p = s.parent[cur];
            if p == store::NONE {
                if !is_root[cur] {
                    return false;
                }
                break;
            }
            cur = p as usize;
        }
        for &n in &path {
            state[n] = 2;
        }
    }
    true
}

// MARK: log

/// One change, as a record of the log.
pub enum Record<'a> {
    Upsert { path: &'a str, flags: u8, size: u64, mtime: u32 },
    Remove { path: &'a str },
    Checkpoint(u64),
    Use { path: &'a str, at: u32 },
}

pub struct Journal {
    file: File,
    buf: Vec<u8>,
    /// Bytes in the file (header included).
    pub len: u64,
}

impl Journal {
    /// Starts a log for `base_id` (replacing any other).
    pub fn create(path: &Path, base_id: u64) -> io::Result<Journal> {
        {
            let mut f = OpenOptions::new().write(true).create(true).truncate(true).open(path)?;
            let mut h = Vec::with_capacity(LOG_HEADER);
            h.extend_from_slice(LOG_MAGIC);
            h.extend_from_slice(&base_id.to_le_bytes());
            f.write_all(&h)?;
        }
        // appended with O_APPEND: every write goes to the end, whoever else writes
        let file = OpenOptions::new().append(true).open(path)?;
        Ok(Journal { file, buf: Vec::new(), len: LOG_HEADER as u64 })
    }

    /// Opens the log of `base_id` for appending after `valid_len` (what `replay` found good).
    pub fn append_to(path: &Path, valid_len: u64) -> io::Result<Journal> {
        let file = OpenOptions::new().append(true).open(path)?;
        file.set_len(valid_len)?;
        Ok(Journal { file, buf: Vec::new(), len: valid_len })
    }

    pub fn push(&mut self, r: Record) {
        let mut body = Vec::with_capacity(96);
        match r {
            Record::Upsert { path, flags, size, mtime } => {
                body.push(1);
                put_str(&mut body, path);
                body.push(flags & KEEP_FLAGS);
                put_varint(&mut body, size);
                put_varint(&mut body, mtime as u64);
            }
            Record::Remove { path } => {
                body.push(2);
                put_str(&mut body, path);
            }
            Record::Checkpoint(id) => {
                body.push(3);
                body.extend_from_slice(&id.to_le_bytes());
            }
            Record::Use { path, at } => {
                body.push(4);
                put_str(&mut body, path);
                body.extend_from_slice(&at.to_le_bytes());
            }
        }
        self.buf.extend_from_slice(&(body.len() as u32).to_le_bytes());
        self.buf.extend_from_slice(&body);
        self.buf.extend_from_slice(&crc32(&body).to_le_bytes());
    }

    /// Appends what was pushed in one write; returns the bytes written.
    pub fn flush(&mut self) -> io::Result<u64> {
        if self.buf.is_empty() {
            return Ok(0);
        }
        self.file.write_all(&self.buf)?;
        let n = self.buf.len() as u64;
        self.len += n;
        self.buf.clear();
        Ok(n)
    }
}

/// What a replay of the log found.
pub struct Replayed {
    pub valid_len: u64,
    pub records: u64,
    pub checkpoint: Option<u64>,
}

/// Applies the log of `base_id` to `store`. A record that is cut or does not add up ends it (the
/// rest was never completely written); a log of another base is not applied at all.
pub fn replay(path: &Path, base_id: u64, store: &mut Store) -> Option<Replayed> {
    let data = std::fs::read(path).ok()?;
    if data.len() < LOG_HEADER || &data[..8] != LOG_MAGIC || u64::from_le_bytes(data[8..16].try_into().ok()?) != base_id {
        return None;
    }
    let mut at = LOG_HEADER;
    let mut out = Replayed { valid_len: LOG_HEADER as u64, records: 0, checkpoint: None };
    while at + 4 <= data.len() {
        let len = u32::from_le_bytes(data[at..at + 4].try_into().unwrap()) as usize;
        if len == 0 || len > (1 << 20) || at + 4 + len + 4 > data.len() {
            break;
        }
        let body = &data[at + 4..at + 4 + len];
        let crc = u32::from_le_bytes(data[at + 4 + len..at + 8 + len].try_into().unwrap());
        if crc32(body) != crc {
            break;
        }
        let mut c = Cursor { b: body, i: 1 };
        match body[0] {
            1 => {
                if let (Some(path), Some(flags), Some(size), Some(mtime)) = (c.str(), c.u8(), c.varint(), c.varint()) {
                    apply_upsert(store, &path, flags, size, mtime as u32);
                }
            }
            2 => {
                if let Some(path) = c.str() {
                    if let Some(id) = store.lookup(&path) {
                        if !store.roots.contains(&id) {
                            store.remove(id);
                        }
                    }
                }
            }
            3 => {
                if let Some(id) = c.u64() {
                    out.checkpoint = Some(id);
                }
            }
            4 => {
                if let (Some(path), Some(t)) = (c.str(), c.u32()) {
                    if let Some(id) = store.lookup(&path) {
                        let e = store.used.entry(id).or_insert((0, 0));
                        e.0 = t;
                        e.1 = e.1.saturating_add(1);
                    }
                }
            }
            _ => {}
        }
        at += 8 + len;
        out.valid_len = at as u64;
        out.records += 1;
    }
    Some(out)
}

/// Puts or updates the item at `path` (its parent must be there).
pub fn apply_upsert(store: &mut Store, path: &str, flags: u8, size: u64, mtime: u32) {
    let Some((parent_path, name)) = path.rsplit_once('/') else { return };
    let parent_path = if parent_path.is_empty() { "/" } else { parent_path };
    let Some(parent) = store.lookup(parent_path) else { return };
    match store.find(parent, name.as_bytes()) {
        Some(id) => store.set_meta(id, size, mtime),
        None => {
            store.insert(parent, &Item { name: name.to_string(), flags: flags & KEEP_FLAGS, size, mtime });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir() -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("rf-index-persist-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn base_and_log_round_trip() {
        let d = dir();
        let mut s = Store::default();
        let r = s.add_root("/r");
        let a = s.insert(r, &Item { name: "a".into(), flags: DIR, size: 0, mtime: 1 });
        s.insert(a, &Item { name: "x.txt".into(), flags: 0, size: 10, mtime: 2 });
        let gone = s.insert(r, &Item { name: "gone".into(), flags: 0, size: 1, mtime: 1 });
        s.remove(gone);
        let cfg = Config { roots: vec!["/r".into()], excludes: vec![], skip_names: vec!["node_modules".into()], journal: "u".into() };
        let (_, id) = save_base(&s, &cfg, 7, 42, &d.join("b")).unwrap();
        let l = load_base(&d.join("b")).unwrap();
        assert_eq!(l.cfg, cfg);
        assert_eq!((l.built_at, l.checkpoint, l.base_id), (7, 42, id));
        let mut st = l.store;
        assert_eq!(st.live(), 3);
        assert!(st.lookup("/r/a/x.txt").is_some() && st.lookup("/r/gone").is_none());

        let mut j = Journal::create(&d.join("l"), id).unwrap();
        j.push(Record::Upsert { path: "/r/a/y.txt", flags: 0, size: 99, mtime: 5 });
        j.push(Record::Remove { path: "/r/a/x.txt" });
        j.push(Record::Checkpoint(77));
        let n = j.flush().unwrap();
        assert!(n < 150, "{n}");
        // a half-written record at the end is ignored
        let mut f = OpenOptions::new().append(true).open(d.join("l")).unwrap();
        f.write_all(&[9, 0, 0, 0, 1, 2]).unwrap();
        let rp = replay(&d.join("l"), id, &mut st).unwrap();
        assert_eq!((rp.records, rp.checkpoint), (3, Some(77)));
        assert!(st.lookup("/r/a/y.txt").is_some() && st.lookup("/r/a/x.txt").is_none());
        // another base's log is not applied
        assert!(replay(&d.join("l"), id + 2, &mut st).is_none());
        let _ = std::fs::remove_dir_all(&d);
    }

    fn sample(d: &std::path::Path) -> (Vec<u8>, u64) {
        let mut s = Store::default();
        let r = s.add_root("/r");
        let a = s.insert(r, &Item { name: "a".into(), flags: DIR, size: 0, mtime: 1 });
        s.insert(a, &Item { name: "x.txt".into(), flags: 0, size: 10, mtime: 2 });
        s.insert(r, &Item { name: "y.txt".into(), flags: 0, size: 1, mtime: 1 });
        let cfg = Config { roots: vec!["/r".into()], ..Config::default() };
        save_base(&s, &cfg, 1, 1, &d.join("b")).unwrap();
        (std::fs::read(d.join("b")).unwrap(), 0)
    }

    /// A damaged base is refused (never a panic): every single-byte change and every cut of a small base is tried.
    #[test]
    fn a_corrupted_base_is_refused_or_loads_whole_never_panics() {
        let d = dir();
        let (good, _) = sample(&d);
        assert!(load_base(&d.join("b")).is_some());
        let mut refused = 0;
        for i in 0..good.len() {
            for flip in [0xFFu8, 0x01, 0x80] {
                let mut bad = good.clone();
                bad[i] ^= flip;
                std::fs::write(d.join("bad"), &bad).unwrap();
                match std::panic::catch_unwind(|| load_base(&d.join("bad"))) {
                    Ok(None) => refused += 1,
                    Ok(Some(l)) => {
                        // what loads must be usable: every name readable, every path buildable
                        for id in 0..l.store.len_slots() as u32 {
                            let _ = l.store.path_of(id);
                        }
                    }
                    Err(_) => panic!("panic at byte {i} flipped by {flip:#x}"),
                }
            }
        }
        assert!(refused > good.len() / 2, "{refused} of {}", good.len());
        for cut in 0..good.len() {
            std::fs::write(d.join("bad"), &good[..cut]).unwrap();
            assert!(std::panic::catch_unwind(|| load_base(&d.join("bad"))).is_ok(), "cut {cut}");
        }
        // a parent cycle and an offset past the names are refused
        let mut s = Store::default();
        let r = s.add_root("/r");
        let a = s.insert(r, &Item { name: "a".into(), flags: DIR, size: 0, mtime: 1 });
        let b = s.insert(a, &Item { name: "b".into(), flags: DIR, size: 0, mtime: 1 });
        assert!(validate(&s, s.len_slots()));
        s.parent[a as usize] = b;
        assert!(!validate(&s, s.len_slots()), "a cycle");
        s.parent[a as usize] = r;
        s.off[b as usize] = 1 << 20;
        assert!(!validate(&s, s.len_slots()), "an offset outside the names");
        let _ = std::fs::remove_dir_all(&d);
    }
}
