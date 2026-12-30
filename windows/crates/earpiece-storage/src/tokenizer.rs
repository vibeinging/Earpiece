use std::collections::{HashMap, HashSet};
#[derive(Debug, Default, PartialEq, Eq, Clone)]
pub struct TokenizedIndex {
    pub term_frequencies: HashMap<String, usize>,
    pub exact_symbols: HashSet<String>,
    pub length: usize,
}
#[derive(Debug, Default, PartialEq, Eq, Clone)]
pub struct TokenizedQuery {
    pub terms: Vec<String>,
    pub exact_symbols: HashSet<String>,
    pub bigrams: HashSet<String>,
}
pub struct FastSearchTokenizer;
impl FastSearchTokenizer {
    pub fn tokenize_for_index(text: &str) -> TokenizedIndex {
        let mut out = TokenizedIndex::default();
        Self::scan(text, |term, exact| {
            if exact {
                out.exact_symbols.insert(term.clone());
            }
            *out.term_frequencies.entry(term).or_default() += 1;
            out.length += 1;
        });
        out
    }
    pub fn tokenize_query(text: &str) -> TokenizedQuery {
        let mut out = TokenizedQuery::default();
        let mut seen = HashSet::new();
        Self::scan(text, |term, exact| {
            if exact {
                out.exact_symbols.insert(term.clone());
            }
            if seen.insert(term.clone()) {
                if !term.is_ascii() && !term.starts_with("u:") {
                    out.bigrams.insert(term.clone());
                }
                out.terms.push(term);
            }
        });
        out
    }
    pub fn bm25(
        frequency: usize,
        length: usize,
        average: f64,
        documents: usize,
        matches: usize,
    ) -> f64 {
        let tf = frequency as f64;
        let idf =
            ((documents.saturating_sub(matches) as f64 + 0.5) / (matches as f64 + 0.5)).ln_1p();
        idf * tf * 2.5 / (tf + 1.5 * (0.25 + 0.75 * length as f64 / average.max(1.)))
    }
    fn scan(text: &str, mut emit: impl FnMut(String, bool)) {
        let mut chars = text.chars().peekable();
        let mut prev = None;
        while let Some(c) = chars.next() {
            if c.is_ascii_alphanumeric() || c == '_' {
                prev = None;
                let mut word = c.to_string();
                while let Some(x) = chars.next_if(|x| x.is_ascii_alphanumeric() || *x == '_') {
                    word.push(x);
                }
                let mut add = |s: &str, exact| {
                    if s.trim_matches('_').is_empty()
                        || s.len() == 1 && !s.as_bytes()[0].is_ascii_digit()
                    {
                        return;
                    }
                    let t = s.to_ascii_lowercase();
                    if !matches!(
                        t.as_str(),
                        "the"
                            | "an"
                            | "of"
                            | "and"
                            | "or"
                            | "to"
                            | "in"
                            | "on"
                            | "for"
                            | "at"
                            | "by"
                            | "with"
                            | "is"
                            | "are"
                            | "was"
                            | "were"
                            | "it"
                            | "this"
                            | "that"
                            | "we"
                            | "you"
                            | "can"
                            | "could"
                            | "would"
                            | "should"
                            | "do"
                            | "does"
                            | "what"
                            | "how"
                            | "why"
                            | "please"
                            | "about"
                    ) {
                        emit(t, exact);
                    }
                };
                add(&word, true);
                let bytes = word.as_bytes();
                let mut start = 0;
                for (i, b) in bytes.iter().enumerate() {
                    if *b == b'_' {
                        add(&word[start..i], false);
                        start = i + 1;
                    } else if i > start
                        && b.is_ascii_uppercase()
                        && (!bytes[i - 1].is_ascii_uppercase()
                            || bytes.get(i + 1).is_some_and(u8::is_ascii_lowercase))
                    {
                        add(&word[start..i], false);
                        start = i;
                    }
                }
                if start > 0 {
                    add(&word[start..], false);
                }
            } else if ('一'..='鿿').contains(&c) {
                if matches!(
                    (c, chars.peek().copied()),
                    ('什', Some('么'))
                        | ('怎', Some('么'))
                        | ('能', Some('否'))
                        | ('一', Some('下'))
                        | ('可', Some('以'))
                        | ('请', Some('问'))
                        | ('然', Some('后'))
                        | ('就', Some('是'))
                        | ('这' | '那', Some('个'))
                ) {
                    chars.next();
                    prev = None;
                    continue;
                }
                if "的了呢吗啊嗯呃吧呀嘛哦是我你他她们这那就也都".contains(c)
                {
                    prev = None;
                    continue;
                }
                if let Some(p) = prev {
                    emit(format!("{p}{c}"), false);
                }
                emit(format!("u:{c}"), false);
                prev = Some(c);
            } else {
                prev = None;
            }
        }
    }
}
#[test]
fn mixed_query() {
    let q = FastSearchTokenizer::tokenize_query("请问 HTTPServer_2 的缓存怎么缓存");
    assert_eq!(
        q.terms,
        [
            "httpserver_2",
            "http",
            "server",
            "2",
            "u:缓",
            "缓存",
            "u:存"
        ]
    );
    assert_eq!(q.bigrams.len(), 1);
    assert!((FastSearchTokenizer::bm25(1, 10, 10., 3, 1) - (8f64 / 3.).ln()).abs() < 1e-10);
}
