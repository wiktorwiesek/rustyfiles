//! The index in memory: one row per file or folder, kept as columns (a name arena and plain
//! arrays), with a hash table from (parent, name) to the row so a change reported as a path finds
//! its row without a string per entry. Rows are linked to their parent's children, so a folder
//! can be compared with what is on disk and a removed folder takes its subtree with it.
//! About 60 bytes a row plus the name.

use std::collections::HashMap;

pub const NONE: u32 = u32::MAX;
const TOMB: u32 = u32::MAX - 1;

pub const DIR: u8 = 1;
pub const HIDDEN: u8 = 2;
pub const ASCII: u8 = 4;
pub const DEAD: u8 = 8;
pub const SYMLINK: u8 = 16;
/// A folder that is one item to the user (an app): listed, not walked into.
pub const PACKAGE: u8 = 32;

/// Folders that are one item to the user (the same list the walking search uses).
pub const PACKAGES: &[&str] = &[
    "app", "bundle", "framework", "photoslibrary", "musiclibrary", "tvlibrary", "plugin", "kext", "xcarchive", "pkg", "rtfd", "pages",
    "numbers", "key", "imovielibrary", "fcpbundle",
];

pub fn is_package_name(name: &str) -> bool {
    name.rsplit_once('.').is_some_and(|(stem, ext)| !stem.is_empty() && PACKAGES.contains(&ext.to_ascii_lowercase().as_str()))
}

/// What is known of one item when it is put in the store.
#[derive(Clone, Debug)]
pub struct Item {
    pub name: String,
    pub flags: u8,
    pub size: u64,
    pub mtime: u32,
}

#[derive(Default)]
pub struct Store {
    pub names: Vec<u8>,
    pub off: Vec<u32>,
    pub nlen: Vec<u16>,
    pub flags: Vec<u8>,
    pub parent: Vec<u32>,
    pub first_child: Vec<u32>,
    pub next_sib: Vec<u32>,
    pub mtime: Vec<u32>,
    pub size: Vec<u64>,
    table: Vec<u32>,
    live: usize,
    tombs: usize,
    free: Vec<u32>,
    garbage: usize,
    /// The folders the index was asked to cover (rows whose name is a full path).
    pub roots: Vec<u32>,
    /// Items the user opened from a result: when, and how many times (by row).
    pub used: HashMap<u32, (u32, u16)>,
}

fn hash(parent: u32, name: &[u8]) -> u64 {
    let mut h = (parent as u64).wrapping_add(1).wrapping_mul(0x9E37_79B9_7F4A_7C15);
    for chunk in name.chunks(8) {
        let mut b = [0u8; 8];
        b[..chunk.len()].copy_from_slice(chunk);
        h = (h.rotate_left(5) ^ u64::from_le_bytes(b)).wrapping_mul(0x517C_C1B7_2722_0A95);
    }
    h ^= name.len() as u64;
    h ^ (h >> 29)
}

impl Store {
    pub fn len_slots(&self) -> usize {
        self.off.len()
    }

    pub fn live(&self) -> usize {
        self.live
    }

    #[inline]
    pub fn name(&self, id: u32) -> &[u8] {
        let i = id as usize;
        let o = self.off[i] as usize;
        &self.names[o..o + self.nlen[i] as usize]
    }

    pub fn name_str(&self, id: u32) -> std::borrow::Cow<'_, str> {
        String::from_utf8_lossy(self.name(id))
    }

    /// The full path of a row.
    pub fn path_of(&self, id: u32) -> String {
        let mut parts: Vec<u32> = Vec::with_capacity(16);
        let mut cur = id;
        while cur != NONE {
            parts.push(cur);
            cur = self.parent[cur as usize];
        }
        let mut out = String::with_capacity(96);
        for (n, &p) in parts.iter().rev().enumerate() {
            let name = self.name_str(p);
            if n > 0 && !out.ends_with('/') {
                out.push('/');
            }
            out.push_str(&name);
        }
        out
    }

    pub fn depth(&self, id: u32) -> u32 {
        let mut d = 0;
        let mut cur = self.parent[id as usize];
        while cur != NONE {
            d += 1;
            cur = self.parent[cur as usize];
        }
        d
    }

    /// Whether `id` is `scope` or inside it.
    pub fn within(&self, id: u32, scope: u32) -> bool {
        let mut cur = id;
        while cur != NONE {
            if cur == scope {
                return true;
            }
            cur = self.parent[cur as usize];
        }
        false
    }

    fn table_cap_for(n: usize) -> usize {
        (n * 2).next_power_of_two().max(64)
    }

    fn grow_table(&mut self) {
        let cap = Self::table_cap_for(self.live + 8);
        self.rehash(cap);
    }

    fn rehash(&mut self, cap: usize) {
        self.table.clear();
        self.table.resize(cap, NONE);
        self.tombs = 0;
        let mask = cap - 1;
        for id in 0..self.off.len() as u32 {
            if self.flags[id as usize] & DEAD != 0 || self.parent[id as usize] == NONE {
                continue;
            }
            let mut i = hash(self.parent[id as usize], self.name(id)) as usize & mask;
            while self.table[i] != NONE {
                i = (i + 1) & mask;
            }
            self.table[i] = id;
        }
    }

    /// The row named `name` inside `parent`.
    pub fn find(&self, parent: u32, name: &[u8]) -> Option<u32> {
        if self.table.is_empty() {
            return None;
        }
        let mask = self.table.len() - 1;
        let mut i = hash(parent, name) as usize & mask;
        loop {
            let e = self.table[i];
            if e == NONE {
                return None;
            }
            if e != TOMB && self.parent[e as usize] == parent && self.name(e) == name {
                return Some(e);
            }
            i = (i + 1) & mask;
        }
    }

    /// The root that holds `path` (or is it), and what is left of the path below it.
    /// With roots inside one another the longest (most specific) one holds the path.
    pub fn root_for<'a>(&self, path: &'a str) -> Option<(u32, &'a str)> {
        let mut best: Option<(u32, &'a str, usize)> = None;
        for &r in &self.roots {
            let rn = self.name_str(r);
            let rn: &str = rn.trim_end_matches('/');
            let rest = if path == rn || (rn.is_empty() && path.starts_with('/')) {
                Some(if rn.is_empty() { path.trim_start_matches('/') } else { "" })
            } else {
                path.strip_prefix(rn).and_then(|rest| rest.strip_prefix('/'))
            };
            if let Some(rest) = rest {
                if best.is_none_or(|b| rn.len() > b.2) {
                    best = Some((r, rest, rn.len()));
                }
            }
        }
        best.map(|b| (b.0, b.1))
    }

    /// The names of the roots (full paths).
    pub fn root_names(&self) -> Vec<String> {
        self.roots.iter().map(|&r| self.name_str(r).into_owned()).collect()
    }

    /// The row for an absolute path.
    pub fn lookup(&self, path: &str) -> Option<u32> {
        let (mut cur, rest) = self.root_for(path)?;
        for comp in rest.split('/').filter(|c| !c.is_empty()) {
            cur = self.find(cur, comp.as_bytes())?;
        }
        Some(cur)
    }

    /// The deepest row that exists on the way to `path`, and the components not found below it.
    pub fn deepest<'a>(&self, path: &'a str) -> Option<(u32, Vec<&'a str>)> {
        let (mut cur, rest) = self.root_for(path)?;
        let comps: Vec<&str> = rest.split('/').filter(|c| !c.is_empty()).collect();
        for (n, comp) in comps.iter().enumerate() {
            match self.find(cur, comp.as_bytes()) {
                Some(c) => cur = c,
                None => return Some((cur, comps[n..].to_vec())),
            }
        }
        Some((cur, Vec::new()))
    }

    fn put_columns(&mut self, parent: u32, item: &Item) -> u32 {
        let bytes = item.name.as_bytes();
        let len = bytes.len().min(u16::MAX as usize);
        let off = self.names.len() as u32;
        self.names.extend_from_slice(&bytes[..len]);
        let mut flags = item.flags & !(DEAD | ASCII);
        if item.name.is_ascii() {
            flags |= ASCII;
        }
        if let Some(id) = self.free.pop() {
            let i = id as usize;
            self.off[i] = off;
            self.nlen[i] = len as u16;
            self.flags[i] = flags;
            self.parent[i] = parent;
            self.first_child[i] = NONE;
            self.next_sib[i] = NONE;
            self.mtime[i] = item.mtime;
            self.size[i] = item.size;
            id
        } else {
            self.off.push(off);
            self.nlen.push(len as u16);
            self.flags.push(flags);
            self.parent.push(parent);
            self.first_child.push(NONE);
            self.next_sib.push(NONE);
            self.mtime.push(item.mtime);
            self.size.push(item.size);
            (self.off.len() - 1) as u32
        }
    }

    /// A root: its name is the full path.
    pub fn add_root(&mut self, path: &str) -> u32 {
        let id = self.put_columns(NONE, &Item { name: path.to_string(), flags: DIR, size: 0, mtime: 0 });
        self.live += 1;
        self.roots.push(id);
        id
    }

    /// Adds an item below `parent`; the caller knows it is not there yet. Hidden follows the parent.
    pub fn insert(&mut self, parent: u32, item: &Item) -> u32 {
        let mut it = item.clone();
        if item.name.starts_with('.') || self.flags[parent as usize] & HIDDEN != 0 {
            it.flags |= HIDDEN;
        }
        let id = self.put_columns(parent, &it);
        self.live += 1;
        self.next_sib[id as usize] = self.first_child[parent as usize];
        self.first_child[parent as usize] = id;
        if (self.live + self.tombs) * 10 >= self.table.len() * 7 {
            self.grow_table();
        } else {
            let mask = self.table.len() - 1;
            let mut i = hash(parent, self.name(id)) as usize & mask;
            loop {
                let e = self.table[i];
                if e == NONE {
                    break;
                }
                if e == TOMB {
                    self.tombs -= 1;
                    break;
                }
                i = (i + 1) & mask;
            }
            self.table[i] = id;
        }
        id
    }

    pub fn set_meta(&mut self, id: u32, size: u64, mtime: u32) {
        self.size[id as usize] = size;
        self.mtime[id as usize] = mtime;
    }

    pub fn children(&self, id: u32) -> Vec<u32> {
        let mut out = Vec::new();
        let mut c = self.first_child[id as usize];
        while c != NONE {
            out.push(c);
            c = self.next_sib[c as usize];
        }
        out
    }

    /// Rewrites `dir`'s child list as exactly `kids` (after the caller removed some).
    pub fn relink(&mut self, dir: u32, kids: &[u32]) {
        let mut next = NONE;
        for &k in kids.iter().rev() {
            self.next_sib[k as usize] = next;
            next = k;
        }
        self.first_child[dir as usize] = next;
    }

    fn table_remove(&mut self, id: u32) {
        if self.table.is_empty() {
            return;
        }
        let mask = self.table.len() - 1;
        let mut i = hash(self.parent[id as usize], self.name(id)) as usize & mask;
        loop {
            let e = self.table[i];
            if e == NONE {
                return;
            }
            if e == id {
                self.table[i] = TOMB;
                self.tombs += 1;
                return;
            }
            i = (i + 1) & mask;
        }
    }

    /// Takes a row and everything below it out. The row must already be out of its parent's child
    /// list (see `relink`, `unlink`).
    pub fn kill_subtree(&mut self, id: u32) {
        let mut stack = vec![id];
        while let Some(n) = stack.pop() {
            let mut c = self.first_child[n as usize];
            while c != NONE {
                stack.push(c);
                c = self.next_sib[c as usize];
            }
            self.table_remove(n);
            self.flags[n as usize] = DEAD;
            self.garbage += self.nlen[n as usize] as usize;
            self.first_child[n as usize] = NONE;
            self.used.remove(&n);
            self.live -= 1;
            self.free.push(n);
        }
        if self.garbage > 1 << 20 && self.garbage * 3 > self.names.len() {
            self.compact_names();
        }
    }

    /// Takes one row out of its parent's list.
    pub fn unlink(&mut self, id: u32) {
        let p = self.parent[id as usize];
        if p == NONE {
            return;
        }
        let kids: Vec<u32> = self.children(p).into_iter().filter(|&k| k != id).collect();
        self.relink(p, &kids);
    }

    pub fn remove(&mut self, id: u32) {
        self.unlink(id);
        self.kill_subtree(id);
    }

    /// The name arena without the names of removed rows.
    pub fn compact_names(&mut self) {
        let mut fresh = Vec::with_capacity(self.names.len() - self.garbage);
        for id in 0..self.off.len() {
            if self.flags[id] & DEAD != 0 {
                continue;
            }
            let o = self.off[id] as usize;
            let l = self.nlen[id] as usize;
            self.off[id] = fresh.len() as u32;
            fresh.extend_from_slice(&self.names[o..o + l]);
        }
        self.names = fresh;
        self.garbage = 0;
    }

    /// Heap bytes the store holds.
    pub fn mem_bytes(&self) -> u64 {
        (self.names.capacity()
            + self.off.capacity() * 4
            + self.nlen.capacity() * 2
            + self.flags.capacity()
            + self.parent.capacity() * 4
            + self.first_child.capacity() * 4
            + self.next_sib.capacity() * 4
            + self.mtime.capacity() * 4
            + self.size.capacity() * 8
            + self.table.capacity() * 4
            + self.free.capacity() * 4
            + self.used.capacity() * 16) as u64
    }

    pub fn shrink(&mut self) {
        self.names.shrink_to_fit();
        self.off.shrink_to_fit();
        self.nlen.shrink_to_fit();
        self.flags.shrink_to_fit();
        self.parent.shrink_to_fit();
        self.first_child.shrink_to_fit();
        self.next_sib.shrink_to_fit();
        self.mtime.shrink_to_fit();
        self.size.shrink_to_fit();
        self.table.shrink_to_fit();
    }

    /// Builds the hash table (after the columns were loaded).
    pub fn finish_load(&mut self) {
        self.live = self.flags.iter().filter(|f| **f & DEAD == 0).count();
        self.free = (0..self.flags.len() as u32).filter(|&i| self.flags[i as usize] & DEAD != 0).collect();
        let cap = Self::table_cap_for(self.live + 8);
        self.rehash(cap);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(name: &str, dir: bool) -> Item {
        Item { name: name.into(), flags: if dir { DIR } else { 0 }, size: 5, mtime: 100 }
    }

    #[test]
    fn insert_find_path_remove() {
        let mut s = Store::default();
        let r = s.add_root("/Users/x");
        let d = s.insert(r, &item("Docs", true));
        let f = s.insert(d, &item("a.txt", false));
        let h = s.insert(d, &item(".hid", false));
        assert_eq!(s.path_of(f), "/Users/x/Docs/a.txt");
        assert_eq!(s.lookup("/Users/x/Docs/a.txt"), Some(f));
        assert_eq!(s.lookup("/Users/x"), Some(r));
        assert!(s.flags[h as usize] & HIDDEN != 0 && s.flags[f as usize] & HIDDEN == 0);
        assert_eq!(s.deepest("/Users/x/Docs/new/deep.txt").map(|(i, c)| (i, c.len())), Some((d, 2)));
        assert_eq!(s.lookup("/Users/y/a"), None);
        s.remove(d);
        assert_eq!(s.lookup("/Users/x/Docs/a.txt"), None);
        assert_eq!(s.live(), 1);
        // a freed row is reused
        let g = s.insert(r, &item("Again", false));
        assert!(g == d || g == f || g == h);
        assert_eq!(s.lookup("/Users/x/Again"), Some(g));
    }

    #[test]
    fn many_rows_survive_growth_and_tombstones() {
        let mut s = Store::default();
        let r = s.add_root("/r");
        let mut ids = Vec::new();
        for i in 0..20_000 {
            ids.push(s.insert(r, &item(&format!("file-{i}.txt"), false)));
        }
        for i in (0..20_000).step_by(2) {
            s.remove(ids[i]);
        }
        for i in 0..20_000 {
            let found = s.find(r, format!("file-{i}.txt").as_bytes());
            assert_eq!(found.is_some(), i % 2 == 1, "{i}");
        }
        assert_eq!(s.live(), 10_001);
    }
}
