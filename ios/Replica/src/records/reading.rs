// Reading content follows src/word-count.ts. Leave Unicode word boundaries
// to Foundation so segmentation uses the reader's language on the device.
use super::{comment_records, markdown};
use crate::Bytes;
use pulldown_cmark::{Event, Tag, TagEnd};
use regex::Regex;
use std::{
    ffi::{CStr, c_char},
    sync::LazyLock,
};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ld_reading(ptr: *const u8, len: usize, ext: *const c_char) -> Bytes {
    Bytes::result(|| {
        let source = std::str::from_utf8(unsafe { crate::input(ptr, len) }).ok()?;
        let format = unsafe { CStr::from_ptr(ext) }.to_str().ok()?;
        let mut text = String::with_capacity(source.len());
        let mut end = 0;
        let mask = matches!(format, "ink" | "fountain");
        for thread in comment_records::parse(source, matches!(format, "txt" | "ink")) {
            let gap = &source[end..thread.from];
            // Adjacent comments can interrupt a single word. Script formats
            // instead preserve line structure and indentation for parsing.
            if mask || end == 0 || !gap.trim().is_empty() {
                text.push_str(gap);
            }
            if mask {
                text.push_str(&blank(&source[thread.from..thread.to]));
            }
            end = thread.to;
        }
        text.push_str(&source[end..]);
        Some(
            match format {
                "txt" => text,
                "ink" => ink(&text),
                "fountain" => fountain(&text, source),
                _ => prose(&text),
            }
            .into_bytes(),
        )
    })
}

fn prose(text: &str) -> String {
    let mut result = String::with_capacity(text.len());
    let mut images = 0;
    for (event, span) in markdown::parser(text).into_offset_iter() {
        match event {
            Event::Start(Tag::Image { .. }) => images += 1,
            Event::End(TagEnd::Image) => images -= 1,
            _ if images != 0 => (),
            // Keep entity spelling and literal code as written. Inline
            // delimiters can occur inside a word, so only blocks separate.
            Event::Code(value) => result.push_str(&value),
            Event::Text(_) | Event::Html(_) | Event::InlineHtml(_) => result.push_str(&text[span]),
            Event::End(
                TagEnd::Emphasis
                | TagEnd::Strong
                | TagEnd::Strikethrough
                | TagEnd::Subscript
                | TagEnd::Superscript
                | TagEnd::Link,
            ) => (),
            Event::End(_) | Event::SoftBreak | Event::HardBreak | Event::Rule => result.push(' '),
            _ => (),
        }
    }
    result
}

fn blank(text: &str) -> String {
    text.chars()
        .map(|c| if c == '\n' { c } else { ' ' })
        .collect()
}

fn ink(text: &str) -> String {
    static COMMENTS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"(?s)/\*.*?(?:\*/|$)|//[^\n]*").unwrap());
    static LOGIC: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?m)^\s*(?:=|~|VAR\b|CONST\b|LIST\b|INCLUDE\b|EXTERNAL\b|TODO:).*$").unwrap()
    });
    static CONTROL: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"(?:->|<-|#)[^\n]*|\{[^{}]*\}").unwrap());
    let text = COMMENTS.replace_all(text, |m: &regex::Captures| blank(&m[0]));
    CONTROL
        .replace_all(&LOGIC.replace_all(&text, ""), "")
        .into_owned()
}

fn fountain(text: &str, original: &str) -> String {
    // A note ends at a blank line or EOF. An unfinished omission is literal.
    static OPEN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\\[^\r\n]|/\*|\[\[").unwrap());
    static END: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"\]\]|\n[ \t]?\r?(?:\n|$)").unwrap());
    static FIELD: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^([A-Za-z][A-Za-z ]*):").unwrap());
    static SECTION: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^#+\s").unwrap());
    let mut visible = String::with_capacity(text.len());
    let (mut start, mut cursor) = (0, 0);
    let mut closed = true;
    while let Some(m) = OPEN.find_at(text, cursor) {
        cursor = m.end();
        cursor = match m.as_str() {
            "/*" if closed => match text[cursor..].find("*/") {
                Some(n) => cursor + n + 2,
                None => {
                    closed = false;
                    continue;
                }
            },
            "[[" => END.find_at(text, cursor).map_or(text.len(), |end| {
                if end.as_str() == "]]" {
                    end.end()
                } else {
                    end.start()
                }
            }),
            _ => continue,
        };
        visible.push_str(&text[start..m.start()]);
        visible.push_str(&blank(&text[m.start()..cursor]));
        start = cursor;
    }
    visible.push_str(&text[start..]);

    let mut result = String::new();
    let (mut first, mut title) = (true, false);
    for (line, raw) in visible.split('\n').zip(original.split('\n')) {
        let mut words = line.trim();
        if words.is_empty() {
            if raw.trim().is_empty() {
                title = false;
            }
            continue;
        }
        if first || title {
            let field = FIELD.captures(line);
            if first {
                title = field.as_ref().is_some_and(|f| {
                    matches!(
                        f[1].to_ascii_lowercase().as_str(),
                        "title"
                            | "credit"
                            | "author"
                            | "authors"
                            | "source"
                            | "draft date"
                            | "contact"
                            | "copyright"
                            | "notes"
                    )
                });
                first = false;
            }
            if let Some(field) = field.filter(|_| title) {
                words = &line[field[0].len()..];
            } else {
                title &= line.starts_with("   ") || line.starts_with('\t');
            }
        }
        if !title
            && (SECTION.is_match(words) || (words.starts_with('=') && !words.starts_with("==")))
        {
            continue;
        }
        result.push_str(words);
        result.push(' ');
    }
    result
}
