//! Matching and ranking over the store: names by exact / prefix / word start / substring / fuzzy,
//! the column filters (kind, extension, size, date), a scope folder, and a boost for what was
//! opened before and what changed lately. The scan is parallel over the rows; only the best
//! `limit` are turned into paths.

use rayon::prelude::*;

use super::fold::{fold, fold_into};
use super::nl::kind_extensions;
use super::store::{DEAD, DIR, HIDDEN, NONE, PACKAGE, Store};

/// What a search asks of the index.
#[derive(Clone, Debug, Default, PartialEq, uniffi::Record)]
pub struct IndexQuery {
    /// Words that must all be in the name.
    pub words: Vec<String>,
    /// Words that must not be.
    pub excluded: Vec<String>,
    pub exts: Vec<String>,
    /// Kinds, comma separated: image, video, audio, pdf, document, archive, spreadsheet, presentation, app, code, text, folder.
    pub kind: Option<String>,
    pub only_files: bool,
    pub size_min: Option<u64>,
    pub size_max: Option<u64>,
    /// Modified from (inclusive) to (exclusive), unix seconds.
    pub mtime_from: Option<i64>,
    pub mtime_to: Option<i64>,
    /// What the period was called ("today", "lastmonth", …, "range"), for the line that says how the query was read.
    pub date_label: Option<String>,
    /// A whole-name pattern with `*` and `?`.
    pub pattern: Option<String>,
    pub regex: Option<String>,
    /// `a/b`: the path has these parts one after the other.
    pub path_terms: Vec<String>,
    /// `in:name`: a folder with this name is on the way to the item.
    pub in_names: Vec<String>,
    /// A folder to search in (its path); everything when empty.
    pub scope: Option<String>,
    pub case_sensitive: bool,
    pub include_hidden: bool,
    /// Below the scope at any depth (off: its own items only).
    pub subfolders: bool,
    /// Some of it was read from plain words ("videos bigger than 500 MB").
    pub natural: bool,
}

impl IndexQuery {
    /// Nothing asked for at all (every row would match).
    pub fn is_empty(&self) -> bool {
        self.words.is_empty()
            && self.excluded.is_empty()
            && self.exts.is_empty()
            && self.kind.is_none()
            && !self.only_files
            && self.size_min.is_none()
            && self.size_max.is_none()
            && self.mtime_from.is_none()
            && self.mtime_to.is_none()
            && self.pattern.is_none()
            && self.regex.is_none()
            && self.path_terms.is_empty()
            && self.in_names.is_empty()
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct IndexHit {
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub mtime: i64,
    pub score: i64,
}

pub struct Found {
    /// (score, row), best first.
    pub rows: Vec<(i64, u32)>,
    /// Rows that matched, also those past the limit.
    pub total: usize,
}

struct Compiled {
    words: Vec<Vec<u8>>,
    excluded: Vec<Vec<u8>>,
    exts: Vec<Vec<u8>>,
    only_dirs: bool,
    only_files: bool,
    size_min: u64,
    size_max: u64,
    mtime_from: i64,
    mtime_to: i64,
    pattern: Option<Vec<u8>>,
    regex: Option<regex::Regex>,
    path_terms: Vec<Vec<u8>>,
    in_names: Vec<Vec<u8>>,
    case: bool,
    hidden: bool,
    scope: Option<u32>,
    subfolders: bool,
    now: i64,
    /// Rank by size or by date when no word ranks the rows.
    by_size: bool,
}

pub enum Compile {
    Ok(Box<CompiledQuery>),
    /// The regex does not compile.
    BadRegex,
    /// The scope folder is not in the index.
    NoScope,
}

pub struct CompiledQuery(Compiled);

fn fold_term(t: &str, case: bool) -> Vec<u8> {
    if case { t.as_bytes().to_vec() } else { fold(t) }
}

pub fn compile(store: &Store, q: &IndexQuery, now: i64) -> Compile {
    let case = q.case_sensitive;
    let mut kinds: Vec<&str> = q.kind.as_deref().map(|k| k.split(',').collect()).unwrap_or_default();
    let only_dirs = kinds.contains(&"folder") && kinds.len() == 1 && q.exts.is_empty();
    kinds.retain(|k| *k != "folder");
    let mut exts: Vec<Vec<u8>> = q.exts.iter().map(|e| e.trim_start_matches('.').to_lowercase().into_bytes()).collect();
    if !kinds.is_empty() {
        // a kind and an extension together: the extensions the kind has
        let from_kinds: Vec<&str> = kinds.iter().flat_map(|k| kind_extensions(k).iter().copied()).collect();
        if exts.is_empty() {
            exts = from_kinds.iter().map(|e| e.as_bytes().to_vec()).collect();
        } else {
            exts.retain(|e| from_kinds.iter().any(|k| k.as_bytes() == e.as_slice()));
            if exts.is_empty() {
                exts.push(b"\0".to_vec());
            }
        }
    }
    let regex = match &q.regex {
        Some(r) => match regex::RegexBuilder::new(r).case_insensitive(!case).build() {
            Ok(r) => Some(r),
            Err(_) => return Compile::BadRegex,
        },
        None => None,
    };
    let scope = match &q.scope {
        Some(p) => match store.lookup(p.trim_end_matches('/')) {
            Some(id) => Some(id),
            None => return Compile::NoScope,
        },
        None => None,
    };
    let pattern = q.pattern.as_ref().map(|p| fold_term(p, case));
    Compile::Ok(Box::new(CompiledQuery(Compiled {
        words: q.words.iter().map(|w| fold_term(w, case)).filter(|w| !w.is_empty()).collect(),
        excluded: q.excluded.iter().map(|w| fold_term(w, case)).filter(|w| !w.is_empty()).collect(),
        exts,
        only_dirs,
        only_files: q.only_files,
        size_min: q.size_min.unwrap_or(0),
        size_max: q.size_max.unwrap_or(u64::MAX),
        mtime_from: q.mtime_from.unwrap_or(i64::MIN),
        mtime_to: q.mtime_to.unwrap_or(i64::MAX),
        pattern,
        regex,
        path_terms: q.path_terms.iter().map(|t| fold(t.trim_matches('/'))).filter(|t| !t.is_empty()).collect(),
        in_names: q.in_names.iter().map(|t| fold(t)).filter(|t| !t.is_empty()).collect(),
        case,
        hidden: q.include_hidden,
        scope,
        subfolders: q.subfolders,
        now,
        by_size: q.size_min.is_some() || q.size_max.is_some(),
    })))
}

#[inline]
fn alnum(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b >= 0x80
}

/// Where the extension starts in a name ("a.txt" → 2); none for ".bashrc" and "a.".
fn ext_at(n: &[u8]) -> Option<usize> {
    let dot = n.iter().rposition(|&b| b == b'.')?;
    (dot > 0 && dot + 1 < n.len()).then_some(dot + 1)
}

fn glob(p: &[u8], s: &[u8]) -> bool {
    let (mut pi, mut si, mut star, mut mark) = (0, 0, usize::MAX, 0);
    while si < s.len() {
        if pi < p.len() && (p[pi] == b'?' || p[pi] == s[si]) {
            pi += 1;
            si += 1;
        } else if pi < p.len() && p[pi] == b'*' {
            star = pi;
            mark = si;
            pi += 1;
        } else if star != usize::MAX {
            pi = star + 1;
            mark += 1;
            si = mark;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == b'*' {
        pi += 1;
    }
    pi == p.len()
}

/// How well `w` is in `hay`: exact name (or name without extension) 1000, prefix 800, start of a word 600, inside 400.
fn tier(hay: &[u8], w: &[u8]) -> Option<i64> {
    if w.is_empty() {
        return Some(0);
    }
    let finder = memchr::memmem::Finder::new(w);
    let mut best: Option<i64> = None;
    for pos in finder.find_iter(hay) {
        let t = if (pos == 0 && w.len() == hay.len()) || (pos == 0 && ext_at(hay).is_some_and(|e| e - 1 == w.len())) {
            1000
        } else if pos == 0 {
            800
        } else if !alnum(hay[pos - 1]) {
            600
        } else {
            400
        };
        best = Some(best.map_or(t, |b| b.max(t)));
        if t == 1000 {
            break;
        }
    }
    best
}

/// The letters of `w` in order inside `hay`, scored by how tightly and how much at word starts; below the substring tiers.
fn fuzzy(hay: &[u8], w: &[u8]) -> Option<i64> {
    let mut wi = 0;
    let mut score = 0i64;
    let mut prev_match = false;
    for (i, &b) in hay.iter().enumerate() {
        if wi < w.len() && b == w[wi] {
            let start = i == 0 || !alnum(hay[i - 1]);
            score += if start { 6 } else if prev_match { 4 } else { 1 };
            wi += 1;
            prev_match = true;
        } else {
            prev_match = false;
        }
    }
    if wi < w.len() {
        return None;
    }
    // loose matches (the letters far apart) are not matches
    let tight = w.len() as i64 * 3;
    (score >= tight).then(|| 200 + score.min(150) - (hay.len() as i64 - w.len() as i64).min(40))
}

impl CompiledQuery {
    fn name_filtering(&self) -> bool {
        let c = &self.0;
        !c.words.is_empty() || c.pattern.is_some() || c.regex.is_some()
    }

    /// Whether rows can be ranked by how well a word matched (else by date or size).
    pub fn ranks_by_name(&self) -> bool {
        !self.0.words.is_empty() && self.0.regex.is_none()
    }

    #[inline]
    fn test(&self, s: &Store, id: u32, buf: &mut Vec<u8>, fuzzy_mode: bool) -> Option<i64> {
        let c = &self.0;
        let i = id as usize;
        let fl = s.flags[i];
        if fl & DEAD != 0 || s.parent[i] == NONE {
            return None;
        }
        if !c.hidden && fl & HIDDEN != 0 {
            return None;
        }
        let is_dir = fl & DIR != 0;
        if (c.only_dirs && !is_dir) || (c.only_files && is_dir) {
            return None;
        }
        if c.size_min > 0 || c.size_max != u64::MAX {
            if is_dir || s.size[i] < c.size_min || s.size[i] > c.size_max {
                return None;
            }
        }
        let mt = s.mtime[i] as i64;
        if mt < c.mtime_from || mt >= c.mtime_to {
            return None;
        }
        let raw = s.name(id);
        if !c.exts.is_empty() {
            if is_dir && fl & PACKAGE == 0 {
                return None;
            }
            let e = ext_at(raw)?;
            let ext = &raw[e..];
            if !c.exts.iter().any(|x| x.len() == ext.len() && x.iter().zip(ext).all(|(a, b)| *a == b.to_ascii_lowercase())) {
                return None;
            }
        }
        if let Some(sc) = c.scope {
            if c.subfolders {
                if s.parent[i] != sc && !s.within(id, sc) || id == sc {
                    return None;
                }
            } else if s.parent[i] != sc {
                return None;
            }
        }
        let hay: &[u8] = if c.case {
            raw
        } else if fl & super::store::ASCII != 0 {
            buf.clear();
            buf.extend(raw.iter().map(|b| b.to_ascii_lowercase()));
            buf
        } else {
            fold_into(&String::from_utf8_lossy(raw), buf);
            buf
        };
        let mut score: i64 = 0;
        if !c.words.is_empty() {
            let mut min_tier = i64::MAX;
            for w in &c.words {
                let t = if fuzzy_mode {
                    // only what the plain pass did not find
                    if w.len() < 3 || c.words.len() > 1 || tier(hay, w).is_some() { return None } else { fuzzy(hay, w)? }
                } else {
                    tier(hay, w)?
                };
                min_tier = min_tier.min(t);
            }
            score = min_tier;
        }
        for w in &c.excluded {
            if memchr::memmem::find(hay, w).is_some() {
                return None;
            }
        }
        if let Some(p) = &c.pattern {
            if !glob(p, hay) {
                return None;
            }
            score = 700;
        }
        if let Some(r) = &c.regex {
            if !r.is_match(&String::from_utf8_lossy(raw)) {
                return None;
            }
            score = 500;
        }
        if !c.path_terms.is_empty() || !c.in_names.is_empty() {
            let full = fold(&s.path_of(id));
            for t in &c.path_terms {
                if memchr::memmem::find(&full, t).is_none() {
                    return None;
                }
            }
            if !c.in_names.is_empty() {
                let parent = fold(&s.path_of(s.parent[i]));
                for t in &c.in_names {
                    if !parent.split(|b| *b == b'/').any(|part| part == t.as_slice()) {
                        return None;
                    }
                }
            }
        }
        if !self.name_filtering() {
            // nothing ranks by name: the biggest or the newest first
            return Some(if c.by_size { s.size[i] as i64 } else { mt });
        }
        score -= (raw.len() as i64 / 4).min(64);
        if is_dir {
            score += if fl & PACKAGE != 0 { 30 } else { 15 };
        }
        score -= (s.depth(id) as i64 * 2).min(24);
        let age_days = (c.now - mt) / 86_400;
        score += if age_days < 7 { 40 } else if age_days < 30 { 20 } else { 0 };
        if fl & HIDDEN != 0 {
            score -= 100;
        }
        if let Some(&(at, count)) = s.used.get(&id) {
            let days = ((c.now - at as i64) / 86_400).max(0);
            score += (150 + (count.min(10) as i64) * 15 - days * 3).max(40);
        }
        Some(score)
    }
}

/// Runs `q` over the store and returns the best `limit` rows.
pub fn run(store: &Store, cq: &CompiledQuery, limit: usize, allow_fuzzy: bool) -> Found {
    let n = store.len_slots();
    const CHUNK: usize = 1 << 14;
    let ranges: Vec<(usize, usize)> = (0..n).step_by(CHUNK).map(|a| (a, (a + CHUNK).min(n))).collect();
    let scan = |fuzzy_mode: bool| -> Vec<(i64, u32)> {
        let parts: Vec<Vec<(i64, u32)>> = ranges
            .par_iter()
            .map(|&(a, b)| {
                let mut buf = Vec::with_capacity(512);
                let mut out = Vec::new();
                for id in a..b {
                    if let Some(sc) = cq.test(store, id as u32, &mut buf, fuzzy_mode) {
                        out.push((sc, id as u32));
                    }
                }
                out
            })
            .collect();
        parts.into_iter().flatten().collect()
    };
    let mut found = scan(false);
    // few names contain it: the letters in order may be what was meant ("pkmgr" → "package-manager")
    if allow_fuzzy && cq.ranks_by_name() && found.len() < 20 && cq.0.pattern.is_none() {
        found.extend(scan(true));
    }
    let total = found.len();
    let cmp = |a: &(i64, u32), b: &(i64, u32)| b.0.cmp(&a.0).then(a.1.cmp(&b.1));
    if limit < found.len() {
        found.select_nth_unstable_by(limit, cmp);
        found.truncate(limit);
    }
    found.sort_unstable_by(cmp);
    Found { rows: found, total }
}

pub fn hits(store: &Store, rows: &[(i64, u32)]) -> Vec<IndexHit> {
    rows.iter()
        .map(|&(score, id)| IndexHit {
            path: store.path_of(id),
            is_dir: store.flags[id as usize] & DIR != 0,
            size: store.size[id as usize],
            mtime: store.mtime[id as usize] as i64,
            score,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::super::store::Item;
    use super::*;

    fn store() -> Store {
        let mut s = Store::default();
        let r = s.add_root("/h");
        let it = |name: &str, dir: bool, size: u64, mtime: u32| Item { name: name.into(), flags: if dir { DIR } else { 0 }, size, mtime };
        let docs = s.insert(r, &it("Documents", true, 0, 1000));
        for (n, size, mt) in [("Raport 2024.pdf", 2_000_000, 2000), ("raport-final.docx", 50_000, 3000), ("Żółć.txt", 10, 10), ("big movie.mp4", 900_000_000, 5000), ("notes.md", 100, 6000), ("my-report.pdf", 5_000_000, 2500)] {
            s.insert(docs, &it(n, false, size, mt));
        }
        s.insert(r, &it("report", true, 0, 1));
        s.insert(r, &it(".hidden-report", false, 5, 1));
        s.insert(r, &it("Safari.app", true, 0, 1));
        s
    }

    fn run_q(s: &Store, q: IndexQuery, limit: usize) -> Vec<String> {
        let Compile::Ok(cq) = compile(s, &q, 100_000) else { panic!("compile") };
        let f = run(s, &cq, limit, true);
        hits(s, &f.rows).into_iter().map(|h| h.path.rsplit('/').next().unwrap().to_string()).collect()
    }

    fn words(w: &str) -> IndexQuery {
        IndexQuery { words: w.split(' ').map(String::from).collect(), subfolders: true, ..IndexQuery::default() }
    }

    #[test]
    fn ranking_exact_prefix_word_substring() {
        let s = store();
        let r = run_q(&s, words("report"), 10);
        // the folder named exactly "report" first, then the prefix, word starts, last the hidden one is out
        assert_eq!(r[0], "report");
        assert_eq!(r.iter().position(|x| x == "my-report.pdf"), Some(r.len() - 1));
        assert!(r.contains(&"Raport 2024.pdf".to_string()) == false, "raport is not report");
        assert!(!r.iter().any(|x| x.starts_with(".hidden")));
        let r = run_q(&s, words("raport"), 10);
        assert_eq!(r, ["Raport 2024.pdf", "raport-final.docx"]);
        // exact name beats a longer one: "notes" is a prefix of notes.md only
        assert_eq!(run_q(&s, words("zolc"), 10), ["Żółć.txt"]);
        assert_eq!(run_q(&s, words("raport 2024"), 10), ["Raport 2024.pdf"]);
        assert_eq!(run_q(&s, words("safari"), 10), ["Safari.app"]);
    }

    #[test]
    fn fuzzy_only_when_few_match() {
        let s = store();
        assert_eq!(run_q(&s, words("rprt"), 10).first().map(String::as_str), Some("report"));
        assert!(run_q(&s, words("qzx"), 10).is_empty());
    }

    #[test]
    fn filters() {
        let s = store();
        let big = IndexQuery { size_min: Some(1_000_000), subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, big, 10), ["big movie.mp4", "my-report.pdf", "Raport 2024.pdf"]);
        let pdfs = IndexQuery { kind: Some("pdf".into()), mtime_from: Some(2200), subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, pdfs, 10), ["my-report.pdf"]);
        let dirs = IndexQuery { kind: Some("folder".into()), subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, dirs, 10).len(), 3);
        let ex = IndexQuery { words: vec!["raport".into()], excluded: vec!["final".into()], subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, ex, 10), ["Raport 2024.pdf"]);
        let rx = IndexQuery { regex: Some("^r.*\\.pdf$".into()), subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, rx, 10), ["Raport 2024.pdf"]);
        let case = IndexQuery { words: vec!["Raport".into()], case_sensitive: true, subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, case, 10), ["Raport 2024.pdf"]);
        let pat = IndexQuery { pattern: Some("*.md".into()), subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, pat, 10), ["notes.md"]);
        let scoped = IndexQuery { words: vec!["report".into()], scope: Some("/h/Documents".into()), subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, scoped, 10), ["my-report.pdf"]);
        let inn = IndexQuery { exts: vec!["pdf".into()], in_names: vec!["documents".into()], subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, inn, 10).len(), 2);
        let path = IndexQuery { path_terms: vec!["documents/raport".into()], subfolders: true, ..IndexQuery::default() };
        assert_eq!(run_q(&s, path, 10).len(), 2);
        let bad = IndexQuery { regex: Some("(".into()), ..IndexQuery::default() };
        assert!(matches!(compile(&s, &bad, 0), Compile::BadRegex));
    }

    #[test]
    fn used_items_rank_higher() {
        let mut s = store();
        let before = run_q(&s, words("raport"), 10);
        let second = s.lookup("/h/Documents/raport-final.docx").unwrap();
        s.used.insert(second, (99_990, 3));
        let after = run_q(&s, words("raport"), 10);
        assert_ne!(before[0], after[0]);
        assert_eq!(after[0], "raport-final.docx");
    }
}
