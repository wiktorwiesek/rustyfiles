//! A typed search read as a query: explicit syntax (`ext:`, `.pdf`, `kind:`, `size:`, `modified:`,
//! `in:`, `regex:`, `case:`, `-word`, `a/b`) and plain words in English and Polish ("pdfy z zeszłego
//! miesiąca", "videos bigger than 500 MB", "zdjęcia z ostatniego tygodnia"). What the words ask for
//! (kinds, sizes, dates) leaves the name part, which keeps only what is left over. Dates are
//! worked out from `now` and the time zone's offset, so a fixed reference date gives fixed answers.

use super::fold::fold;
use super::query::IndexQuery;

#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct IndexParseContext {
    /// Unix seconds.
    pub now: i64,
    /// Seconds east of UTC for the day boundaries.
    pub tz_offset: i32,
    /// 1 KB = 1000 bytes (as macOS counts) instead of 1024.
    pub decimal_sizes: bool,
}

struct Tok {
    raw: String,
    fold: String,
    quoted: bool,
    used: bool,
}

// MARK: civil dates

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (if m <= 2 { y + 1 } else { y }, m, d)
}

struct Clock {
    now: i64,
    off: i64,
}

impl Clock {
    fn day(&self) -> i64 {
        (self.now + self.off).div_euclid(86_400)
    }

    /// Unix seconds of local midnight of civil day `d` (days since 1970).
    fn at(&self, d: i64) -> i64 {
        d * 86_400 - self.off
    }

    fn month_start(&self, y: i64, m: i64) -> i64 {
        let (y, m) = (y + (m - 1).div_euclid(12), (m - 1).rem_euclid(12) + 1);
        self.at(days_from_civil(y, m, 1))
    }

    fn ymd(&self) -> (i64, i64, i64) {
        civil_from_days(self.day())
    }

    /// `n` months before `now`, at the same time of day (the day of month clamped).
    fn months_ago(&self, n: i64) -> i64 {
        let (y, m, d) = self.ymd();
        let total = y * 12 + (m - 1) - n;
        let (ny, nm) = (total.div_euclid(12), total.rem_euclid(12) + 1);
        let dim = days_from_civil(if nm == 12 { ny + 1 } else { ny }, if nm == 12 { 1 } else { nm + 1 }, 1) - days_from_civil(ny, nm, 1);
        self.at(days_from_civil(ny, nm, d.min(dim))) + (self.now + self.off).rem_euclid(86_400)
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Unit {
    Day,
    Week,
    Month,
    Year,
}

fn unit_word(w: &str) -> Option<Unit> {
    Some(match w {
        "day" | "days" | "dzien" | "dni" | "dzień" => Unit::Day,
        "week" | "weeks" | "tydzien" | "tygodnie" | "tygodni" | "tygodnia" => Unit::Week,
        "month" | "months" | "miesiac" | "miesiace" | "miesiecy" | "miesiaca" => Unit::Month,
        "year" | "years" | "rok" | "lata" | "lat" | "roku" => Unit::Year,
        _ => return None,
    })
}

fn ago(c: &Clock, n: i64, u: Unit) -> i64 {
    match u {
        Unit::Day => c.now - n * 86_400,
        Unit::Week => c.now - n * 7 * 86_400,
        Unit::Month => c.months_ago(n),
        Unit::Year => c.months_ago(n * 12),
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Span {
    Today,
    Yesterday,
    ThisWeek,
    LastWeek,
    ThisMonth,
    LastMonth,
    ThisYear,
    LastYear,
    Roll(Unit),
}

/// Phrases for a period, folded (no accents), without a leading "in" / "w" / "z" (those are skipped before).
const SPANS: &[(&str, Span)] = &[
    ("today", Span::Today),
    ("dzisiaj", Span::Today),
    ("dzis", Span::Today),
    ("dzisiejsze", Span::Today),
    ("yesterday", Span::Yesterday),
    ("wczoraj", Span::Yesterday),
    ("wczorajsze", Span::Yesterday),
    ("this week", Span::ThisWeek),
    ("tym tygodniu", Span::ThisWeek),
    ("tego tygodnia", Span::ThisWeek),
    ("ten tydzien", Span::ThisWeek),
    ("last week", Span::LastWeek),
    ("previous week", Span::LastWeek),
    ("zeszlego tygodnia", Span::LastWeek),
    ("zeszlym tygodniu", Span::LastWeek),
    ("zeszly tydzien", Span::LastWeek),
    ("poprzedniego tygodnia", Span::LastWeek),
    ("poprzednim tygodniu", Span::LastWeek),
    ("ubieglego tygodnia", Span::LastWeek),
    ("ubieglym tygodniu", Span::LastWeek),
    ("ubiegly tydzien", Span::LastWeek),
    ("poprzedni tydzien", Span::LastWeek),
    ("past week", Span::Roll(Unit::Week)),
    ("ostatniego tygodnia", Span::Roll(Unit::Week)),
    ("ostatnim tygodniu", Span::Roll(Unit::Week)),
    ("ostatni tydzien", Span::Roll(Unit::Week)),
    ("this month", Span::ThisMonth),
    ("tym miesiacu", Span::ThisMonth),
    ("tego miesiaca", Span::ThisMonth),
    ("ten miesiac", Span::ThisMonth),
    ("last month", Span::LastMonth),
    ("previous month", Span::LastMonth),
    ("zeszlego miesiaca", Span::LastMonth),
    ("zeszlym miesiacu", Span::LastMonth),
    ("zeszly miesiac", Span::LastMonth),
    ("poprzedniego miesiaca", Span::LastMonth),
    ("poprzednim miesiacu", Span::LastMonth),
    ("ubieglego miesiaca", Span::LastMonth),
    ("ubieglym miesiacu", Span::LastMonth),
    ("past month", Span::Roll(Unit::Month)),
    ("ostatniego miesiaca", Span::Roll(Unit::Month)),
    ("ostatnim miesiacu", Span::Roll(Unit::Month)),
    ("ostatni miesiac", Span::Roll(Unit::Month)),
    ("this year", Span::ThisYear),
    ("tym roku", Span::ThisYear),
    ("tego roku", Span::ThisYear),
    ("ten rok", Span::ThisYear),
    ("last year", Span::LastYear),
    ("previous year", Span::LastYear),
    ("zeszlego roku", Span::LastYear),
    ("zeszlym roku", Span::LastYear),
    ("zeszly rok", Span::LastYear),
    ("poprzedniego roku", Span::LastYear),
    ("ubieglego roku", Span::LastYear),
    ("ubieglym roku", Span::LastYear),
    ("past year", Span::Roll(Unit::Year)),
    ("ostatniego roku", Span::Roll(Unit::Year)),
    ("ostatnim roku", Span::Roll(Unit::Year)),
    ("ostatni rok", Span::Roll(Unit::Year)),
];

const PREPS: &[&str] = &["in", "the", "from", "during", "within", "over", "w", "z", "ze", "we", "ciagu", "since", "od"];

const MONTHS: &[(&[&str], i64)] = &[
    (&["january", "jan", "styczen", "styczniu", "stycznia"], 1),
    (&["february", "feb", "luty", "lutym", "lutego"], 2),
    (&["march", "mar", "marzec", "marcu", "marca"], 3),
    (&["april", "apr", "kwiecien", "kwietniu", "kwietnia"], 4),
    (&["may", "maj", "maju", "maja"], 5),
    (&["june", "jun", "czerwiec", "czerwcu", "czerwca"], 6),
    (&["july", "jul", "lipiec", "lipcu", "lipca"], 7),
    (&["august", "aug", "sierpien", "sierpniu", "sierpnia"], 8),
    (&["september", "sep", "sept", "wrzesien", "wrzesniu", "wrzesnia"], 9),
    (&["october", "oct", "pazdziernik", "pazdzierniku", "pazdziernika"], 10),
    (&["november", "nov", "listopad", "listopadzie", "listopada"], 11),
    (&["december", "dec", "grudzien", "grudniu", "grudnia"], 12),
];

fn month_word(w: &str) -> Option<i64> {
    MONTHS.iter().find(|(names, _)| names.contains(&w)).map(|(_, m)| *m)
}

/// The start and end of a period (end open), and the key the interface names it by.
fn span_range(c: &Clock, s: Span) -> ((Option<i64>, Option<i64>), &'static str) {
    let today = c.day();
    let (y, m, _) = c.ymd();
    let monday = today - (today + 3).rem_euclid(7);
    match s {
        Span::Today => ((Some(c.at(today)), Some(c.at(today + 1))), "today"),
        Span::Yesterday => ((Some(c.at(today - 1)), Some(c.at(today))), "yesterday"),
        Span::ThisWeek => ((Some(c.at(monday)), Some(c.at(monday + 7))), "thisweek"),
        Span::LastWeek => ((Some(c.at(monday - 7)), Some(c.at(monday))), "lastweek"),
        Span::ThisMonth => ((Some(c.month_start(y, m)), Some(c.month_start(y, m + 1))), "thismonth"),
        Span::LastMonth => ((Some(c.month_start(y, m - 1)), Some(c.month_start(y, m))), "lastmonth"),
        Span::ThisYear => ((Some(c.month_start(y, 1)), Some(c.month_start(y + 1, 1))), "thisyear"),
        Span::LastYear => ((Some(c.month_start(y - 1, 1)), Some(c.month_start(y, 1))), "lastyear"),
        Span::Roll(u) => ((Some(ago(c, 1, u)), None), "range"),
    }
}

// MARK: sizes

fn unit_bytes(u: &str, decimal: bool) -> Option<f64> {
    let k = if decimal { 1000.0 } else { 1024.0 };
    Some(match u {
        "b" | "byte" | "bytes" | "bajt" | "bajtow" | "bajty" => 1.0,
        "k" | "kb" | "kib" | "kilobajt" | "kilobajtow" | "kilobajty" => k,
        "m" | "mb" | "mib" | "mega" | "megabajt" | "megabajtow" | "megabajty" | "megabyte" | "megabytes" => k * k,
        "g" | "gb" | "gib" | "giga" | "gigabajt" | "gigabajtow" | "gigabajty" | "gigabyte" | "gigabytes" => k * k * k,
        "t" | "tb" | "tib" | "tera" | "terabajt" | "terabajtow" | "terabajty" | "terabyte" | "terabytes" => k * k * k * k,
        _ => return None,
    })
}

/// "500mb", "1.5gb", "1,5 gb": the bytes, and the tokens it takes (1 or 2). A bare number is no size.
fn size_value(toks: &[Tok], i: usize, decimal: bool) -> Option<(u64, usize)> {
    let t = toks.get(i)?;
    if t.quoted || t.used {
        return None;
    }
    let s = t.fold.replace(',', ".");
    let split = s.find(|ch: char| !(ch.is_ascii_digit() || ch == '.')).unwrap_or(s.len());
    let (num, unit) = s.split_at(split);
    let n: f64 = num.parse().ok()?;
    if !n.is_finite() || n < 0.0 {
        return None;
    }
    if !unit.is_empty() {
        let m = unit_bytes(unit, decimal)?;
        return Some(((n * m) as u64, 1));
    }
    let next = toks.get(i + 1)?;
    if next.used || next.quoted {
        return None;
    }
    let m = unit_bytes(&next.fold, decimal)?;
    Some(((n * m) as u64, 2))
}

#[derive(Clone, Copy)]
enum Cmp {
    Min(i64),
    Max(i64),
}

const COMPARATORS: &[(&str, Cmp)] = &[
    ("bigger than", Cmp::Min(1)),
    ("larger than", Cmp::Min(1)),
    ("greater than", Cmp::Min(1)),
    ("more than", Cmp::Min(1)),
    ("over", Cmp::Min(1)),
    ("above", Cmp::Min(1)),
    ("at least", Cmp::Min(0)),
    ("wieksze niz", Cmp::Min(1)),
    ("wieksza niz", Cmp::Min(1)),
    ("wiekszy niz", Cmp::Min(1)),
    ("wieksze od", Cmp::Min(1)),
    ("wieksza od", Cmp::Min(1)),
    ("wiekszy od", Cmp::Min(1)),
    ("wiekszych niz", Cmp::Min(1)),
    ("powyzej", Cmp::Min(1)),
    ("ponad", Cmp::Min(1)),
    ("co najmniej", Cmp::Min(0)),
    ("minimum", Cmp::Min(0)),
    ("min", Cmp::Min(0)),
    ("od", Cmp::Min(0)),
    ("smaller than", Cmp::Max(-1)),
    ("less than", Cmp::Max(-1)),
    ("under", Cmp::Max(-1)),
    ("below", Cmp::Max(-1)),
    ("at most", Cmp::Max(0)),
    ("up to", Cmp::Max(0)),
    ("mniejsze niz", Cmp::Max(-1)),
    ("mniejsza niz", Cmp::Max(-1)),
    ("mniejszy niz", Cmp::Max(-1)),
    ("mniejsze od", Cmp::Max(-1)),
    ("mniejsza od", Cmp::Max(-1)),
    ("mniejszy od", Cmp::Max(-1)),
    ("mniejszych niz", Cmp::Max(-1)),
    ("ponizej", Cmp::Max(-1)),
    ("co najwyzej", Cmp::Max(0)),
    ("maksymalnie", Cmp::Max(0)),
    ("maks", Cmp::Max(0)),
    ("max", Cmp::Max(0)),
    ("do", Cmp::Max(0)),
];

/// A size in the explicit form: `>10mb`, `<5k`, `1mb..1gb`, `10mb` (at least).
fn size_range(v: &str, decimal: bool) -> (Option<u64>, Option<u64>) {
    let one = |s: &str| -> Option<u64> {
        let toks = [Tok { raw: s.into(), fold: s.to_lowercase(), quoted: false, used: false }];
        let s = &toks[0].fold;
        let split = s.find(|ch: char| !(ch.is_ascii_digit() || ch == '.' || ch == ',')).unwrap_or(s.len());
        let (num, unit) = s.split_at(split);
        let n: f64 = num.replace(',', ".").parse().ok()?;
        let m = if unit.is_empty() { 1.0 } else { unit_bytes(unit, decimal)? };
        Some((n * m) as u64)
    };
    let v = v.trim();
    if let Some((a, b)) = v.split_once("..") {
        return (one(a), one(b));
    }
    if let Some(r) = v.strip_prefix(">=") {
        return (one(r), None);
    }
    if let Some(r) = v.strip_prefix('>') {
        return (one(r).map(|x| x + 1), None);
    }
    if let Some(r) = v.strip_prefix("<=") {
        return (None, one(r));
    }
    if let Some(r) = v.strip_prefix('<') {
        return (None, one(r).map(|x| x.saturating_sub(1)));
    }
    (one(v), None)
}

// MARK: kinds

/// The kind a word names, and whether the word is also an ordinary word for names ("code", "app").
fn kind_word(w: &str) -> Option<(&'static str, bool)> {
    Some(match w {
        "photo" | "photos" | "picture" | "pictures" | "image" | "images" | "pic" | "pics" | "zdjecie" | "zdjecia" | "zdjec" | "foto" | "fotka" | "fotki"
        | "obraz" | "obrazy" | "obrazki" | "grafika" | "grafiki" => ("image", false),
        "video" | "videos" | "movie" | "movies" | "film" | "filmy" | "filmow" | "wideo" | "nagranie" | "nagrania" | "klip" | "klipy" => ("video", false),
        "music" | "song" | "songs" | "audio" | "sound" | "sounds" | "muzyka" | "muzyke" | "piosenki" | "piosenka" | "utwory" | "utwor" | "dzwiek"
        | "dzwieki" => ("audio", false),
        "pdf" | "pdfs" | "pdfy" | "pdfow" | "pdfa" => ("pdf", false),
        "document" | "documents" | "doc" | "docs" | "dokument" | "dokumenty" | "dokumentow" => ("document", false),
        "archive" | "archives" | "zip" | "zips" | "archiwum" | "archiwa" | "archiwow" | "zipy" => ("archive", false),
        "spreadsheet" | "spreadsheets" | "arkusz" | "arkusze" | "tabela" | "tabele" => ("spreadsheet", false),
        "presentation" | "presentations" | "slides" | "prezentacja" | "prezentacje" => ("presentation", false),
        "code" | "source" | "sources" | "kod" | "kody" | "zrodla" => ("code", true),
        "folder" | "folders" | "directory" | "directories" | "katalog" | "katalogi" | "foldery" => ("folder", true),
        "app" | "apps" | "application" | "applications" | "program" | "programs" | "programy" | "aplikacja" | "aplikacje" => ("app", true),
        "text" | "tekst" | "teksty" => ("text", true),
        _ => return None,
    })
}

const KEYS: &[&str] = &[
    "ext", "extension", "rozszerzenie", "kind", "type", "is", "rodzaj", "typ", "size", "rozmiar", "modified", "mod", "date", "dm", "zmieniono", "data", "in", "regex", "re",
];

const STOP: &[&str] = &[
    "from", "of", "the", "a", "an", "in", "on", "with", "files", "file", "all", "my", "show", "find", "and", "or", "that", "are", "w", "z", "ze", "we", "na", "pliki",
    "plik", "moje", "wszystkie", "i", "oraz", "lub", "pokaz", "znajdz", "dla", "po", "mam", "mi",
];

pub fn kind_extensions(kind: &str) -> &'static [&'static str] {
    match kind {
        "image" => &["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "jxl", "svg", "ico", "icns", "raw", "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "psd", "psb"],
        "video" => &["mp4", "m4v", "mov", "mkv", "avi", "wmv", "webm", "flv", "mpg", "mpeg", "m2ts", "mts", "ts", "3gp", "ogv", "vob"],
        "audio" => &["mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "ogg", "opus", "wma", "alac", "mid", "midi", "caf"],
        "pdf" => &["pdf"],
        "document" => &["doc", "docx", "odt", "rtf", "pages", "key", "ppt", "pptx", "odp", "epub", "xls", "xlsx", "xlsm", "ods", "numbers", "csv", "tsv", "pdf", "txt", "md", "markdown", "log", "text", "nfo"],
        "archive" => &["zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst", "iso", "dmg", "cab", "lz", "lzma"],
        "spreadsheet" => &["xls", "xlsx", "xlsm", "ods", "numbers", "csv", "tsv"],
        "presentation" => &["key", "ppt", "pptx", "odp"],
        "app" => &["app", "pkg", "dmg", "exe", "msi", "command", "sh"],
        "code" => &["rs", "swift", "c", "h", "cpp", "hpp", "cc", "m", "mm", "js", "ts", "tsx", "jsx", "py", "rb", "go", "java", "kt", "cs", "php", "html", "css", "scss", "json", "toml", "yaml", "yml", "xml", "sql", "lua", "dart", "zig"],
        "text" => &["txt", "md", "markdown", "log", "text", "nfo"],
        _ => &[],
    }
}

// MARK: parsing

fn tokenize(text: &str) -> Vec<Tok> {
    let mut out = Vec::new();
    let (mut cur, mut quoted, mut in_quote, mut started) = (String::new(), false, false, false);
    let mut push = |cur: &mut String, quoted: &mut bool, started: &mut bool| {
        if *started && !cur.is_empty() {
            out.push(Tok { raw: cur.clone(), fold: String::from_utf8(fold(cur)).unwrap_or_default(), quoted: *quoted, used: false });
        }
        cur.clear();
        *quoted = false;
        *started = false;
    };
    for c in text.chars() {
        if c == '"' {
            in_quote = !in_quote;
            quoted = true;
            started = true;
        } else if c.is_whitespace() && !in_quote {
            push(&mut cur, &mut quoted, &mut started);
        } else {
            cur.push(c);
            started = true;
        }
    }
    push(&mut cur, &mut quoted, &mut started);
    out
}

struct Reader<'a> {
    c: Clock,
    decimal: bool,
    toks: Vec<Tok>,
    q: &'a mut IndexQuery,
    /// Kinds that are also ordinary name words: taken only if the rest of the query is more than a name.
    soft: Vec<(usize, &'static str)>,
    structured: bool,
}

impl Reader<'_> {
    fn phrase(&self, i: usize, words: &str) -> Option<usize> {
        let parts: Vec<&str> = words.split(' ').collect();
        for (k, w) in parts.iter().enumerate() {
            let t = self.toks.get(i + k)?;
            if t.used || t.quoted || t.fold != *w {
                return None;
            }
        }
        Some(parts.len())
    }

    fn mark(&mut self, i: usize, n: usize) {
        for t in &mut self.toks[i..i + n] {
            t.used = true;
        }
    }

    /// Prepositions right before a period ("in the last week", "z zeszłego miesiąca") go with it.
    fn eat_preps_before(&mut self, i: usize) {
        let mut k = i;
        while k > 0 && !self.toks[k - 1].used && !self.toks[k - 1].quoted && PREPS.contains(&self.toks[k - 1].fold.as_str()) {
            k -= 1;
            self.toks[k].used = true;
        }
    }

    fn set_dates(&mut self, from: Option<i64>, to: Option<i64>, label: &str) {
        // the later reading narrows an earlier one
        if let Some(f) = from {
            self.q.mtime_from = Some(self.q.mtime_from.map_or(f, |o| o.max(f)));
        }
        if let Some(t) = to {
            self.q.mtime_to = Some(self.q.mtime_to.map_or(t, |o| o.min(t)));
        }
        self.q.date_label = Some(if self.q.date_label.is_some() { "range".into() } else { label.into() });
        self.structured = true;
    }

    fn try_date(&mut self, i: usize) -> bool {
        // a named period
        for (p, s) in SPANS {
            if let Some(n) = self.phrase(i, p) {
                // "in the last week" counts back from now; "last week" is the calendar week before this one
                let counting = i >= 2 && self.toks[i - 1].fold == "the" && matches!(self.toks[i - 2].fold.as_str(), "in" | "within" | "over");
                let s = match (s, counting) {
                    (Span::LastWeek, true) => &Span::Roll(Unit::Week),
                    (Span::LastMonth, true) => &Span::Roll(Unit::Month),
                    (Span::LastYear, true) => &Span::Roll(Unit::Year),
                    _ => s,
                };
                let (r, key) = span_range(&self.c, *s);
                self.eat_preps_before(i);
                self.mark(i, n);
                self.set_dates(r.0, r.1, key);
                return true;
            }
        }
        let fold_at = |r: &Reader, k: usize| r.toks.get(i + k).filter(|t| !t.used && !t.quoted).map(|t| t.fold.clone());
        let num = |s: &Option<String>| s.as_ref().and_then(|s| s.parse::<i64>().ok());
        let w0 = fold_at(self, 0);
        // "last 3 days", "ostatnich 7 dni"
        if matches!(w0.as_deref(), Some("last" | "past" | "ostatnich" | "ostatnie" | "ostatnia")) {
            if let (Some(n), Some(u)) = (num(&fold_at(self, 1)), fold_at(self, 2).as_deref().and_then(unit_word)) {
                let from = ago(&self.c, n.clamp(0, 10_000), u);
                self.eat_preps_before(i);
                self.mark(i, 3);
                self.set_dates(Some(from), None, "range");
                return true;
            }
        }
        // "older than 30 days", "starsze niż 2 tygodnie" / "newer than …"
        for (words, older) in [("older than", true), ("starsze niz", true), ("starszy niz", true), ("starsza niz", true), ("newer than", false), ("nowsze niz", false), ("nowszy niz", false), ("nowsza niz", false), ("mlodsze niz", false)] {
            if let Some(n0) = self.phrase(i, words) {
                if let (Some(n), Some(u)) = (num(&fold_at(self, n0)), fold_at(self, n0 + 1).as_deref().and_then(unit_word)) {
                    let t = ago(&self.c, n.clamp(0, 10_000), u);
                    self.mark(i, n0 + 2);
                    if older {
                        self.set_dates(None, Some(t), "range");
                    } else {
                        self.set_dates(Some(t), None, "range");
                    }
                    return true;
                }
            }
        }
        // a year, with a word before it ("in 2024", "z roku 2024"), or a month (and a year)
        if let Some(m) = w0.as_deref().and_then(month_word) {
            // "may" and "mar" are ordinary words: a month needs a preposition before it or a year after it
            let year = num(&fold_at(self, 1)).filter(|y| (1970..2200).contains(y));
            let prep = i > 0 && !self.toks[i - 1].used && PREPS.contains(&self.toks[i - 1].fold.as_str());
            let since = i > 0 && matches!(self.toks[i - 1].fold.as_str(), "since" | "od");
            if prep || year.is_some() {
                let (cy, cm, _) = self.c.ymd();
                let y = year.unwrap_or(if m > cm { cy - 1 } else { cy });
                self.eat_preps_before(i);
                self.mark(i, if year.is_some() { 2 } else { 1 });
                let from = self.c.month_start(y, m);
                let to = if since { None } else { Some(self.c.month_start(y, m + 1)) };
                self.set_dates(Some(from), to, "range");
                return true;
            }
        }
        if let Some(y) = num(&w0).filter(|y| (1970..2200).contains(y)) {
            let prep = i > 0 && !self.toks[i - 1].used && matches!(self.toks[i - 1].fold.as_str(), "in" | "from" | "during" | "w" | "z" | "ze" | "we" | "roku" | "since" | "od");
            if prep {
                let since = matches!(self.toks[i - 1].fold.as_str(), "since" | "od");
                // "z roku 2024": "roku" goes too
                if self.toks[i - 1].fold == "roku" && i > 1 {
                    self.eat_preps_before(i - 1);
                }
                self.eat_preps_before(i);
                self.mark(i - 0, 1);
                self.toks[i - 1].used = true;
                let from = self.c.month_start(y, 1);
                let to = if since { None } else { Some(self.c.month_start(y + 1, 1)) };
                self.set_dates(Some(from), to, "range");
                return true;
            }
        }
        false
    }

    fn try_size(&mut self, i: usize) -> bool {
        // ">500mb", "<=10 mb"
        if let Some(t) = self.toks.get(i).filter(|t| !t.used && !t.quoted) {
            let f = t.fold.clone();
            for (sym, cmp) in [(">=", Cmp::Min(0)), ("<=", Cmp::Max(0)), (">", Cmp::Min(1)), ("<", Cmp::Max(-1))] {
                if let Some(rest) = f.strip_prefix(sym) {
                    let mut toks_used = 1;
                    let v = if rest.is_empty() {
                        let probe: Vec<Tok> = self.toks[i + 1..].iter().map(|t| Tok { raw: t.raw.clone(), fold: t.fold.clone(), quoted: t.quoted, used: t.used }).collect();
                        size_value(&probe, 0, self.decimal).map(|(v, n)| {
                            toks_used += n;
                            v
                        })
                    } else {
                        let (lo, hi) = size_range(rest, self.decimal);
                        lo.or(hi).filter(|_| rest.chars().any(|c| c.is_ascii_alphabetic()))
                    };
                    if let Some(v) = v {
                        self.mark(i, toks_used);
                        self.apply_size(cmp, v);
                        return true;
                    }
                }
            }
        }
        for (words, cmp) in COMPARATORS {
            if let Some(n) = self.phrase(i, words) {
                if let Some((v, k)) = size_value(&self.toks, i + n, self.decimal) {
                    // a unit is needed after "do" and "od" ("do 10 MB" is a size, "od marca" is not)
                    self.mark(i, n + k);
                    self.apply_size(*cmp, v);
                    return true;
                }
            }
        }
        false
    }

    fn apply_size(&mut self, cmp: Cmp, v: u64) {
        match cmp {
            Cmp::Min(d) => {
                let m = (v as i64 + d).max(0) as u64;
                self.q.size_min = Some(self.q.size_min.map_or(m, |o| o.max(m)));
            }
            Cmp::Max(d) => {
                let m = (v as i64 + d).max(0) as u64;
                self.q.size_max = Some(self.q.size_max.map_or(m, |o| o.min(m)));
            }
        }
        self.structured = true;
    }

    fn add_kind(&mut self, kind: &str) {
        let mut kinds: Vec<&str> = self.q.kind.as_deref().map(|k| k.split(',').collect()).unwrap_or_default();
        if !kinds.contains(&kind) {
            kinds.push(kind);
        }
        self.q.kind = Some(kinds.join(","));
    }

    fn try_kind(&mut self, i: usize) -> bool {
        let Some(t) = self.toks.get(i).filter(|t| !t.used && !t.quoted) else { return false };
        let Some((kind, soft)) = kind_word(&t.fold) else { return false };
        // "source code", "kod źródłowy": the second word goes with the first
        let mut n = 1;
        if let Some(next) = self.toks.get(i + 1).filter(|t| !t.used && !t.quoted) {
            if (t.fold == "source" && next.fold == "code") || (t.fold == "kod" && next.fold == "zrodlowy") || (t.fold == "text" && next.fold == "files") {
                n = 2;
            }
        }
        if soft {
            self.soft.push((i, kind));
            // a pair counts for both words
            if n == 2 {
                self.soft.push((i + 1, ""));
            }
            return false;
        }
        self.mark(i, n);
        self.add_kind(kind);
        self.structured = true;
        true
    }

    /// Explicit `key:value` words. Returns whether the token was one. Reading them does not make
    /// the query "natural" (the line that says how plain words were understood).
    fn try_syntax(&mut self, i: usize) -> bool {
        let before = self.structured;
        let r = self.syntax_word(i);
        self.structured = before;
        r
    }

    fn syntax_word(&mut self, i: usize) -> bool {
        let t = &self.toks[i];
        if t.used || t.quoted {
            return false;
        }
        let raw = t.raw.clone();
        let lower = raw.to_lowercase();
        let value_of = |keys: &[&str]| -> Option<String> {
            for k in keys {
                if let Some(v) = lower.strip_prefix(k) {
                    if !v.is_empty() {
                        return Some(raw[k.len()..].to_string());
                    }
                }
            }
            None
        };
        if lower == "case:" || lower == "case:on" || lower == "case:yes" || lower == "matchcase" || lower == "case:true" {
            self.q.case_sensitive = true;
        } else if lower == "case:off" || lower == "case:no" || lower == "case:false" {
            self.q.case_sensitive = false;
        } else if let Some(v) = value_of(&["regex:", "re:"]) {
            self.q.regex = Some(v);
        } else if let Some(v) = value_of(&["ext:", "extension:", "rozszerzenie:"]) {
            for e in v.split([',', ';', '|']).map(|e| e.trim_matches('.').to_lowercase()).filter(|e| !e.is_empty()) {
                if !self.q.exts.contains(&e) {
                    self.q.exts.push(e);
                }
            }
        } else if let Some(v) = value_of(&["kind:", "type:", "is:", "rodzaj:", "typ:"]) {
            let f = String::from_utf8(fold(&v)).unwrap_or_default();
            let f = f.trim_start_matches('=');
            match kind_word(f).map(|k| k.0).or(match f {
                "file" | "files" | "plik" | "pliki" => Some("file"),
                _ => None,
            }) {
                Some("file") => self.q.only_files = true,
                Some(k) => self.add_kind(k),
                None => {
                    if !self.q.exts.contains(&f.to_string()) {
                        self.q.exts.push(f.to_string());
                    }
                }
            }
        } else if let Some(v) = value_of(&["size:", "rozmiar:"]) {
            let (lo, hi) = size_range(&v, self.decimal);
            if let Some(lo) = lo {
                self.q.size_min = Some(self.q.size_min.map_or(lo, |o| o.max(lo)));
            }
            if let Some(hi) = hi {
                self.q.size_max = Some(self.q.size_max.map_or(hi, |o| o.min(hi)));
            }
        } else if let Some(v) = value_of(&["modified:", "mod:", "date:", "dm:", "zmieniono:", "data:"]) {
            let (from, to, label) = date_range(&self.c, &v);
            if from.is_some() || to.is_some() {
                self.set_dates(from, to, label);
            }
        } else if let Some(v) = value_of(&["in:"]) {
            if v.starts_with('/') || v.starts_with('~') {
                let p = if let Some(rest) = v.strip_prefix('~') { format!("{}{}", std::env::var("HOME").unwrap_or_default(), rest) } else { v };
                self.q.scope = Some(p.trim_end_matches('/').to_string());
            } else {
                self.q.in_names.push(v);
            }
        } else if lower.ends_with(':') && KEYS.contains(&&lower[..lower.len() - 1]) {
            // a key still being typed asks for nothing
        } else if lower.len() > 1 && (lower.starts_with('!') || lower.starts_with('-')) {
            let w = raw[1..].to_string();
            self.q.excluded.push(w);
        } else if lower == "!" || lower == "-" {
            // half-typed
        } else if let Some(e) = lower.strip_prefix("*.").filter(|e| !e.is_empty() && !e.contains(['*', '?', '/'])) {
            // "*.tar.gz": the last extension, and the whole suffix as part of the name
            let last = e.rsplit('.').next().unwrap_or(e).to_string();
            if !self.q.exts.contains(&last) {
                self.q.exts.push(last);
            }
            if e.contains('.') {
                self.q.words.push(e.to_string());
            }
        } else if lower.starts_with('.') && lower.len() > 1 && lower.len() <= 9 && lower[1..].chars().all(|c| c.is_ascii_alphanumeric()) && !self.q.words.contains(&lower) {
            // ".pdf" is an extension
            self.q.exts.push(lower[1..].to_string());
        } else if lower.contains(['*', '?']) {
            self.q.pattern = Some(raw);
        } else if raw.contains('/') && raw.trim_matches('/').contains('/') {
            self.q.path_terms.push(raw.trim_matches('/').to_string());
        } else {
            return false;
        }
        self.toks[i].used = true;
        true
    }
}

/// A period named in the explicit form: today, yesterday, thisweek, lastweek, thismonth, lastmonth,
/// thisyear, lastyear, 2024, 2024-03, 2024-03-15, >2024-03-15, <…, a..b.
fn date_range(c: &Clock, v: &str) -> (Option<i64>, Option<i64>, &'static str) {
    let v = String::from_utf8(fold(v)).unwrap_or_default();
    let named = [
        ("today", Span::Today),
        ("dzisiaj", Span::Today),
        ("dzis", Span::Today),
        ("yesterday", Span::Yesterday),
        ("wczoraj", Span::Yesterday),
        ("thisweek", Span::ThisWeek),
        ("lastweek", Span::LastWeek),
        ("thismonth", Span::ThisMonth),
        ("lastmonth", Span::LastMonth),
        ("thisyear", Span::ThisYear),
        ("lastyear", Span::LastYear),
    ];
    if let Some((_, s)) = named.iter().find(|(n, _)| *n == v) {
        let (r, key) = span_range(c, *s);
        return (r.0, r.1, key);
    }
    // a date: (start, end) of the year, month or day
    let one = |s: &str| -> Option<(i64, i64)> {
        let p: Vec<i64> = s.split('-').map(|x| x.parse().ok()).collect::<Option<_>>()?;
        match p.as_slice() {
            [y] if (1970..2200).contains(y) => Some((c.month_start(*y, 1), c.month_start(*y + 1, 1))),
            [y, m] if (1..=12).contains(m) => Some((c.month_start(*y, *m), c.month_start(*y, *m + 1))),
            [y, m, d] if (1..=12).contains(m) && (1..=31).contains(d) => {
                let day = days_from_civil(*y, *m, *d);
                Some((c.at(day), c.at(day + 1)))
            }
            _ => None,
        }
    };
    if let Some((a, b)) = v.split_once("..") {
        return (one(a).map(|x| x.0), one(b).map(|x| x.1), "range");
    }
    if let Some(r) = v.strip_prefix(">=").or_else(|| v.strip_prefix('>')) {
        return (one(r).map(|x| if v.starts_with(">=") { x.0 } else { x.1 }), None, "range");
    }
    if let Some(r) = v.strip_prefix("<=").or_else(|| v.strip_prefix('<')) {
        return (None, one(r).map(|x| if v.starts_with("<=") { x.1 } else { x.0 }), "range");
    }
    match one(&v) {
        Some((a, b)) => (Some(a), Some(b), "range"),
        None => (None, None, "range"),
    }
}

/// Reads a typed search.
pub fn parse(text: &str, ctx: IndexParseContext) -> IndexQuery {
    let mut q = IndexQuery { subfolders: true, ..IndexQuery::default() };
    let toks = tokenize(text);
    let mut r = Reader { c: Clock { now: ctx.now, off: ctx.tz_offset as i64 }, decimal: ctx.decimal_sizes, toks, q: &mut q, soft: Vec::new(), structured: false };
    // explicit syntax first (it needs no context), then the plain words in order
    for i in 0..r.toks.len() {
        r.try_syntax(i);
    }
    let mut i = 0;
    while i < r.toks.len() {
        if r.toks[i].used || r.toks[i].quoted {
            i += 1;
            continue;
        }
        if r.try_size(i) || r.try_date(i) || r.try_kind(i) {
            i += 1;
            continue;
        }
        i += 1;
    }
    // words that are also names ("code", "app") count as kinds when something else makes the query one
    let soft = std::mem::take(&mut r.soft);
    let structured = r.structured;
    let rest_words = r.toks.iter().filter(|t| !t.used && !soft.iter().any(|(k, _)| r.toks[*k].fold == t.fold)).filter(|t| t.quoted || !STOP.contains(&t.fold.as_str())).count();
    if !soft.is_empty() && (structured || rest_words == 0) {
        for (idx, kind) in soft {
            r.toks[idx].used = true;
            if !kind.is_empty() {
                r.add_kind(kind);
            }
            r.structured = true;
        }
    }
    let natural = r.structured;
    let toks = std::mem::take(&mut r.toks);
    // a kind of folders and kinds of files cannot both hold; folders go if anything else is asked
    for t in toks {
        if t.used {
            continue;
        }
        if natural && !t.quoted && STOP.contains(&t.fold.as_str()) {
            continue;
        }
        q.words.push(t.raw);
    }
    q.natural = natural;
    if let Some(k) = &q.kind {
        let kinds: Vec<&str> = k.split(',').collect();
        if kinds.contains(&"folder") && kinds.len() > 1 {
            q.kind = Some(kinds.into_iter().filter(|k| *k != "folder").collect::<Vec<_>>().join(","));
        }
    }
    q.include_hidden = q.words.iter().chain(&q.path_terms).any(|w| w.starts_with('.'));
    q
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2026-12-01 (a Tuesday), 12:00 UTC, in UTC.
    fn ctx() -> IndexParseContext {
        IndexParseContext { now: days_from_civil(2026, 12, 1) * 86_400 + 12 * 3600, tz_offset: 0, decimal_sizes: true }
    }

    fn day(y: i64, m: i64, d: i64) -> i64 {
        days_from_civil(y, m, d) * 86_400
    }

    #[test]
    fn civil_round_trip() {
        for z in [-800_000, -1, 0, 1, 19_000, 20_424, 80_000] {
            let (y, m, d) = civil_from_days(z);
            assert_eq!(days_from_civil(y, m, d), z);
        }
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!((days_from_civil(2026, 12, 1) + 3).rem_euclid(7), 1, "a Tuesday");
    }

    #[test]
    fn kinds_in_both_languages() {
        for (t, k) in [("pdfy", "pdf"), ("pdfs", "pdf"), ("zdjęcia", "image"), ("photos", "image"), ("filmy", "video"), ("videos", "video"), ("muzyka", "audio"), ("dokumenty", "document"), ("archiwa", "archive"), ("kod", "code"), ("music", "audio")] {
            let q = parse(t, ctx());
            assert_eq!(q.kind.as_deref(), Some(k), "{t}");
            assert!(q.words.is_empty() && q.natural, "{t}: {q:?}");
        }
        let q = parse("faktury pdfy", ctx());
        assert_eq!((q.kind.as_deref(), q.words.as_slice()), (Some("pdf"), ["faktury".to_string()].as_slice()));
        // an ordinary word that is also a kind stays a name when the rest is a name
        let q = parse("invoice code", ctx());
        assert!(q.kind.is_none() && q.words == ["invoice", "code"]);
        let q = parse("code from last month", ctx());
        assert_eq!(q.kind.as_deref(), Some("code"));
    }

    #[test]
    fn sizes_in_both_languages() {
        let q = parse("większe niż 500 MB", ctx());
        assert_eq!((q.size_min, q.size_max), (Some(500_000_001), None));
        let q = parse("bigger than 500MB", ctx());
        assert_eq!(q.size_min, Some(500_000_001));
        let q = parse("filmy mniejsze niż 1,5 GB", ctx());
        assert_eq!((q.kind.as_deref(), q.size_max), (Some("video"), Some(1_499_999_999)));
        let q = parse("videos under 10mb", ctx());
        assert_eq!(q.size_max, Some(9_999_999));
        let q = parse("co najmniej 2 gb", ctx());
        assert_eq!(q.size_min, Some(2_000_000_000));
        let q = parse("size:1mb..1gb", ctx());
        assert_eq!((q.size_min, q.size_max, q.natural), (Some(1_000_000), Some(1_000_000_000), false));
        let q = parse(">10mb photos", ctx());
        assert_eq!((q.size_min, q.kind.as_deref()), (Some(10_000_001), Some("image")));
        let mut c = ctx();
        c.decimal_sizes = false;
        assert_eq!(parse("over 1 mb", c).size_min, Some(1_048_577));
        // a bare number is a name word
        let q = parse("over 500", ctx());
        assert_eq!((q.size_min, q.words.len()), (None, 2));
    }

    #[test]
    fn dates_in_both_languages() {
        let c = ctx();
        let q = parse("pdfy z zeszłego miesiąca", c);
        assert_eq!((q.kind.as_deref(), q.mtime_from, q.mtime_to, q.date_label.as_deref()), (Some("pdf"), Some(day(2026, 11, 1)), Some(day(2026, 12, 1)), Some("lastmonth")));
        let q = parse("pdfs from last month", c);
        assert_eq!((q.mtime_from, q.mtime_to), (Some(day(2026, 11, 1)), Some(day(2026, 12, 1))));
        assert!(q.words.is_empty(), "{q:?}");
        let q = parse("last month", c);
        assert_eq!(q.mtime_from, Some(day(2026, 11, 1)));
        let q = parse("dzisiaj", c);
        assert_eq!((q.mtime_from, q.mtime_to, q.date_label.as_deref()), (Some(day(2026, 12, 1)), Some(day(2026, 12, 2)), Some("today")));
        let q = parse("today", c);
        assert_eq!(q.mtime_from, Some(day(2026, 12, 1)));
        let q = parse("wczoraj", c);
        assert_eq!(q.mtime_from, Some(day(2026, 11, 30)));
        let q = parse("zdjęcia z ostatniego tygodnia", c);
        assert_eq!((q.kind.as_deref(), q.mtime_from, q.mtime_to), (Some("image"), Some(c.now - 7 * 86_400), None));
        let q = parse("photos in the last week", c);
        assert_eq!((q.mtime_from, q.words.len()), (Some(c.now - 7 * 86_400), 0));
        let q = parse("last week", c);
        assert_eq!((q.mtime_from, q.mtime_to), (Some(day(2026, 11, 23)), Some(day(2026, 11, 30))));
        let q = parse("w tym tygodniu", c);
        assert_eq!((q.mtime_from, q.mtime_to), (Some(day(2026, 11, 30)), Some(day(2026, 12, 7))));
        let q = parse("filmy z zeszłego roku", c);
        assert_eq!((q.mtime_from, q.mtime_to), (Some(day(2025, 1, 1)), Some(day(2026, 1, 1))));
        let q = parse("raporty w marcu 2024", c);
        assert_eq!((q.mtime_from, q.mtime_to, q.words.as_slice()), (Some(day(2024, 3, 1)), Some(day(2024, 4, 1)), ["raporty".to_string()].as_slice()));
        let q = parse("in 2024", c);
        assert_eq!((q.mtime_from, q.mtime_to), (Some(day(2024, 1, 1)), Some(day(2025, 1, 1))));
        let q = parse("last 3 days", c);
        assert_eq!(q.mtime_from, Some(c.now - 3 * 86_400));
        let q = parse("starsze niż 2 tygodnie", c);
        assert_eq!(q.mtime_to, Some(c.now - 14 * 86_400));
        let q = parse("z ostatniego miesiąca", c);
        assert_eq!(q.mtime_from, Some(day(2026, 11, 1) + 12 * 3600));
        // a month name needs a preposition: "may" alone is a word
        let q = parse("may notes", c);
        assert!(q.mtime_from.is_none() && q.words == ["may", "notes"]);
        // the time zone moves the day boundary
        let mut tz = c;
        tz.tz_offset = 3600;
        assert_eq!(parse("today", tz).mtime_from, Some(day(2026, 12, 1) - 3600));
        // a plain year in a name is a name
        let q = parse("report 2024", c);
        assert!(q.mtime_from.is_none() && q.words == ["report", "2024"] && !q.natural);
    }

    #[test]
    fn explicit_syntax() {
        let c = ctx();
        let q = parse("invoice ext:pdf,docx .png -draft !old \"my file\" docs/2024 case: regex:^a.*z$", c);
        assert_eq!(q.words, ["invoice", "my file"]);
        assert_eq!(q.exts, ["pdf", "docx", "png"]);
        assert_eq!(q.excluded, ["draft", "old"]);
        assert_eq!(q.path_terms, ["docs/2024"]);
        assert!(q.case_sensitive && q.regex.as_deref() == Some("^a.*z$") && !q.natural);
        let q = parse("kind:image modified:2024-03 in:/Users/x/Docs *.tar.gz", c);
        assert_eq!((q.kind.as_deref(), q.mtime_from, q.mtime_to, q.scope.as_deref()), (Some("image"), Some(day(2024, 3, 1)), Some(day(2024, 4, 1)), Some("/Users/x/Docs")));
        assert_eq!((q.exts.as_slice(), q.words.as_slice()), (["gz".to_string()].as_slice(), ["tar.gz".to_string()].as_slice()));
        let q = parse("IMG_*", c);
        assert_eq!(q.pattern.as_deref(), Some("IMG_*"));
        let q = parse("modified:>2026-11-15", c);
        assert_eq!((q.mtime_from, q.mtime_to), (Some(day(2026, 11, 16)), None));
        let q = parse("rodzaj:wideo size:>1gb", c);
        assert_eq!((q.kind.as_deref(), q.size_min), (Some("video"), Some(1_000_000_001)));
        assert!(parse(".bashrc", c).include_hidden || parse(".bashrc", c).exts == ["bashrc"]);
        // half-typed keys ask for nothing
        let q = parse("ext: -", c);
        assert!(q.exts.is_empty() && q.excluded.is_empty());
    }
}
