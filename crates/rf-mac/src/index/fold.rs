//! Folding of names for matching: lower case, and Latin letters with marks as their plain letters
//! ("Żółć" and "zolc" are the same word), so a query typed without Polish letters finds the name.

const LATIN1: [&str; 64] = [
    "a", "a", "a", "a", "a", "a", "ae", "c",
    "e", "e", "e", "e", "i", "i", "i", "i",
    "d", "n", "o", "o", "o", "o", "o", "×",
    "o", "u", "u", "u", "u", "y", "th", "ss",
    "a", "a", "a", "a", "a", "a", "ae", "c",
    "e", "e", "e", "e", "i", "i", "i", "i",
    "d", "n", "o", "o", "o", "o", "o", "÷",
    "o", "u", "u", "u", "u", "y", "th", "y",
];

const LATIN_EXT_A: [&str; 128] = [
    "a", "a", "a", "a", "a", "a", "c", "c",
    "c", "c", "c", "c", "c", "c", "d", "d",
    "d", "d", "e", "e", "e", "e", "e", "e",
    "e", "e", "e", "e", "g", "g", "g", "g",
    "g", "g", "g", "g", "h", "h", "h", "h",
    "i", "i", "i", "i", "i", "i", "i", "i",
    "i", "i", "ij", "ij", "j", "j", "k", "k",
    "k", "l", "l", "l", "l", "l", "l", "l",
    "l", "l", "l", "n", "n", "n", "n", "n",
    "n", "n", "n", "n", "o", "o", "o", "o",
    "o", "o", "oe", "oe", "r", "r", "r", "r",
    "r", "r", "s", "s", "s", "s", "s", "s",
    "s", "s", "t", "t", "t", "t", "t", "t",
    "u", "u", "u", "u", "u", "u", "u", "u",
    "u", "u", "u", "u", "w", "w", "y", "y",
    "y", "z", "z", "z", "z", "z", "z", "s",
];

/// The folded form of `c`, appended to `out`.
fn fold_char(c: char, out: &mut Vec<u8>) {
    let cp = c as u32;
    let mapped = match cp {
        0xC0..=0xFF => Some(LATIN1[(cp - 0xC0) as usize]),
        0x100..=0x17F => Some(LATIN_EXT_A[(cp - 0x100) as usize]),
        _ => None,
    };
    match mapped {
        Some(s) => out.extend_from_slice(s.as_bytes()),
        None => {
            // combining marks (an accent typed as its own character) disappear
            if (0x300..0x370).contains(&cp) {
                return;
            }
            let mut buf = [0u8; 4];
            for l in c.to_lowercase() {
                out.extend_from_slice(l.encode_utf8(&mut buf).as_bytes());
            }
        }
    }
}

/// `name` folded, appended to `out` (cleared first).
pub fn fold_into(name: &str, out: &mut Vec<u8>) {
    out.clear();
    if name.is_ascii() {
        out.extend(name.bytes().map(|b| b.to_ascii_lowercase()));
        return;
    }
    for c in name.chars() {
        fold_char(c, out);
    }
}

pub fn fold(name: &str) -> Vec<u8> {
    let mut v = Vec::with_capacity(name.len());
    fold_into(name, &mut v);
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folds_polish_and_other_latin() {
        assert_eq!(fold("Żółć Gęślą Jaźń"), b"zolc gesla jazn");
        assert_eq!(fold("Straße ÆØ café"), b"strasse aeo cafe");
        assert_eq!(fold("IMG_001.JPG"), b"img_001.jpg");
        // a combining accent is dropped
        assert_eq!(fold("e\u{301}"), b"e");
        assert_eq!(fold("Привет"), "привет".as_bytes());
    }
}
