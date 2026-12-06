#[path = "../../../server/comment_records.rs"]
mod comment_records;
#[path = "../../../server/markdown.rs"]
mod markdown;
mod reading;

use crate::Bytes;
use std::ops::Range;

// An undo may remove text added before a peer attached a conversation.
// Require every old record to survive as the same untouched source items
// and still parse as a complete record, including any replies.
pub(super) fn preserved(
    before: &ropey::Rope,
    after: &ropey::Rope,
    edits: &[super::Edit],
    plain: bool,
) -> bool {
    let spans = |rope: &ropey::Rope| {
        let units = |byte| rope.char_to_utf16_cu(rope.byte_to_char(byte));
        comment_records::parse(&rope.to_string(), plain)
            .into_iter()
            .map(|thread| units(thread.from)..units(thread.to))
            .collect::<Vec<_>>()
    };
    let mut expected = spans(before);
    if expected.is_empty() {
        return true;
    }
    for edit in edits {
        let start = edit.start as usize;
        let end = start + edit.length as usize;
        let inserted = edit.text.encode_utf16().count();
        for span in &mut expected {
            if end <= span.start {
                span.start = span.start - edit.length as usize + inserted;
                span.end = span.end - edit.length as usize + inserted;
            } else if start < span.end {
                return false;
            }
        }
    }
    let actual = spans(after);
    expected.iter().all(|span| {
        actual
            .binary_search_by_key(&span.start, |s| s.start)
            .is_ok_and(|i| actual[i] == *span)
    })
}

// Keep exact thread spans for marker identity. A single displayed gap can
// cover several threads and the blank lines separating them. Match
// hiddenRanges in src/editor-comments.ts, including Markdown block separators.
fn ranges(source: &str, plain: bool) -> serde_json::Value {
    let threads = comment_records::parse(source, plain);
    let mut spans: Vec<Range<usize>> = Vec::new();
    let mut simple = true;
    let mut cursor = 0;
    // Ordinary prose edits can shift records without reparsing when there
    // is no competing record syntax, fenced code, HTML or link context.
    let complex =
        |s: &str| s.contains('[') || (!plain && s.contains([']', '<', '>', '`', '~', '|', '\\']));
    for thread in &threads {
        let mut span = thread.from..thread.to;
        simple &= !complex(&source[cursor..span.start])
            && !complex(&source[span.start + 2..span.end - 2]);
        cursor = span.end;
        let start = source[..span.start].rfind('\n').map_or(0, |n| n + 1);
        let end = source[span.end..]
            .find('\n')
            .map_or(source.len(), |n| span.end + n);
        if source[start..span.start].trim().is_empty() && source[span.end..end].trim().is_empty() {
            span = start..(end + 1).min(source.len());
        }
        if let Some(last) = spans.last_mut()
            && source[last.end..span.start].trim().is_empty()
        {
            let line = source[..last.start].rsplit('\n').next().unwrap_or_default();
            last.end = if line.trim().is_empty() {
                span.end
            } else {
                span.end.min(end)
            };
        } else {
            spans.push(span);
        }
    }
    simple &= !complex(&source[cursor..]);
    let text_end = source.trim_end().len();
    let mut blocks = None;
    for span in &mut spans {
        if span.start == 0 || !source[..span.start].ends_with('\n') {
            continue;
        }
        let above = source[..span.start].trim_end();
        if above.is_empty() {
            continue;
        }
        let end = above.len() + source[above.len()..].find('\n').unwrap();
        if span.end < text_end {
            if plain || end + 1 == span.start || !source[..span.end].ends_with('\n') {
                continue;
            }
            let blocks = blocks.get_or_insert_with(|| {
                markdown::parser(source)
                    .into_offset_iter()
                    .filter_map(|(event, range)| {
                        use pulldown_cmark::{Event, Tag};
                        matches!(event, Event::Start(Tag::Table(_) | Tag::HtmlBlock))
                            .then_some(range)
                    })
                    .collect::<Vec<_>>()
            });
            if !blocks.iter().any(|r| r.contains(&(above.len() - 1))) {
                continue;
            }
        }
        span.start = end;
        if source[..span.end].ends_with('\n') {
            span.end -= 1;
        }
    }
    let rope = ropey::Rope::from_str(source);
    let units = |byte| rope.char_to_utf16_cu(rope.byte_to_char(byte));
    let hidden: Vec<_> = spans
        .iter()
        .map(|r| [units(r.start), units(r.end)])
        .collect();
    let records: Vec<_> = threads
        .iter()
        .map(|r| [units(r.from), units(r.to)])
        .collect();
    serde_json::json!({"hidden": hidden, "records": records, "simple": simple})
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ld_records(ptr: *const u8, len: usize, plain: bool) -> Bytes {
    Bytes::result(|| {
        let source = std::str::from_utf8(unsafe { crate::input(ptr, len) }).ok()?;
        serde_json::to_vec(&ranges(source, plain)).ok()
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ld_headings(ptr: *const u8, len: usize) -> Bytes {
    use pulldown_cmark::{Event, Tag, TagEnd};
    Bytes::result(|| {
        let source = std::str::from_utf8(unsafe { crate::input(ptr, len) }).ok()?;
        let mut headings = Vec::new();
        let mut title = String::new();
        let (mut start, mut offset) = (0, 0);
        let mut level = None;
        for (event, span) in markdown::parser(source).into_offset_iter() {
            match event {
                // The editor treats Setext underlines as ordinary source.
                Event::Start(Tag::Heading { level: depth, .. })
                    if source[span.start..].starts_with('#')
                        && source[span.start..]
                            .trim_start_matches('#')
                            .starts_with([' ', '\t']) =>
                {
                    let line = source[..span.start].rfind('\n').map_or(0, |i| i + 1);
                    offset += source[start..line].encode_utf16().count();
                    start = line;
                    level = Some(depth as u8);
                    title.clear();
                }
                Event::End(TagEnd::Heading(_)) => {
                    if let Some(depth) = level.take() {
                        headings
                            .push(serde_json::json!({"offset":offset,"level":depth,"title":title}));
                    }
                }
                Event::Text(text) | Event::Code(text) | Event::InlineHtml(text)
                    if level.is_some() =>
                {
                    title.push_str(&text);
                }
                _ => (),
            }
        }
        serde_json::to_vec(&headings).ok()
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ld_preview(ptr: *const u8, len: usize) -> Bytes {
    Bytes::result(|| {
        let source = std::str::from_utf8(unsafe { crate::input(ptr, len) }).ok()?;
        let rope = ropey::Rope::from_str(source);
        let units = |byte| rope.char_to_utf16_cu(rope.byte_to_char(byte));
        let mut items = Vec::new();
        markdown::preview(source, |range, kind, value| {
            let tag = match kind {
                markdown::Preview::Image => "image",
                markdown::Preview::Link => "link",
                markdown::Preview::Task => "task",
                markdown::Preview::Literal => "literal",
            };
            items.push((units(range.start), units(range.end), tag, value.to_owned()));
        });
        // Inline spans come from the same grammar as the server, including
        // nested emphasis, escaped punctuation and spans crossing soft breaks.
        if source.contains(['|', '*', '_', '~', '^', '`', '-', '+', '.', ')']) {
            use pulldown_cmark::{Event, Tag, TagEnd};
            let mut table = false;
            let mut lists = 0usize;
            for (event, range) in markdown::parser(source).into_offset_iter() {
                let (kind, value) = match event {
                    Event::Start(Tag::List(_)) => {
                        lists += 1;
                        continue;
                    }
                    Event::End(TagEnd::List(_)) => {
                        lists -= 1;
                        continue;
                    }
                    // Only explicit line breaks inside a list paragraph stay
                    // tight. Mark just the newline so editing either line keeps
                    // the layout until the next incremental preview arrives.
                    Event::SoftBreak | Event::HardBreak if lists > 0 => {
                        if let Some(index) = source[range.clone()].find('\n') {
                            let at = units(range.start + index);
                            items.push((at, at + 1, "continuation", String::new()));
                        }
                        continue;
                    }
                    Event::Start(Tag::Table(_)) => {
                        table = true;
                        ("table", String::new())
                    }
                    Event::End(TagEnd::Table) => {
                        table = false;
                        continue;
                    }
                    Event::Start(Tag::Link { dest_url, .. }) if table => {
                        ("link", dest_url.to_string())
                    }
                    Event::Start(Tag::Emphasis) => ("italic", "1".into()),
                    Event::Start(Tag::Strong) => ("bold", "2".into()),
                    Event::Start(Tag::Strikethrough) => ("strike", "2".into()),
                    Event::Start(Tag::Subscript) => ("sub", "1".into()),
                    Event::Start(Tag::Superscript) => ("sup", "1".into()),
                    Event::Code(_) => {
                        let width = source[range.clone()]
                            .bytes()
                            .take_while(|b| *b == b'`')
                            .count();
                        ("code", width.to_string())
                    }
                    _ => continue,
                };
                items.push((units(range.start), units(range.end), kind, value));
            }
        }
        serde_json::to_vec(&items).ok()
    })
}

#[cfg(test)]
mod tests {
    use super::ranges;
    fn hidden(source: &str, plain: bool) -> Vec<[usize; 2]> {
        serde_json::from_value(ranges(source, plain)["hidden"].take()).unwrap()
    }
    #[test]
    fn standalone_and_separated_records() {
        let r = "[[comment(A): Hi]]";
        let text = format!("A\n\n{r}\n\n{r}");
        let map = ranges(&text, true);
        assert_eq!(map["records"].as_array().unwrap().len(), 2);
        assert_eq!(hidden(&text, true), [[1, text.len()]]);
        assert_eq!(hidden(&format!("A\n{r}\n"), true), [[1, 2 + r.len()]]);
        let table = "|a|b|\n|-|-|";
        let text = format!("{table}\n\n{r}\nNext");
        assert_eq!(
            hidden(&text, false),
            [[table.len(), table.len() + 2 + r.len()]]
        );
        assert_eq!(
            hidden(&text, true),
            [[table.len() + 2, table.len() + 3 + r.len()]]
        );
        assert_eq!(ranges("[[comment(A): ]]", true)["simple"], false);
    }
    #[test]
    fn utf16_records_and_literal_code() {
        let record = "[[comment(S): hello]]";
        let source = format!("🍊{record}\n`{record}`");
        assert_eq!(hidden(&source, false), [[2, 2 + record.len()]]);
        assert_eq!(hidden(&source, true).len(), 2);
        let source = format!("A\n{record}\nB\n{record}");
        assert_eq!(hidden(&source, false), [[2, 24], [25, 47]]);
    }
}
