//! Shared by the service and the native editor. Offsets here are UTF-8 bytes.
use super::markdown::parser;
use std::{ops::Range, sync::LazyLock};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) struct MessageText {
    pub(super) name: String,
    pub(super) body: String,
}
#[derive(Debug)]
pub(super) struct Thread {
    pub(super) from: usize,
    pub(super) to: usize,
    pub(super) messages: Vec<MessageText>,
}
static PATTERN: LazyLock<regex::Regex> = LazyLock::new(|| {
    regex::Regex::new(
        r"\[\[comment\(((?:\\[^\r\n]|[^\\)\r\n])*)\):[ \t]*((?:\\[^\r\n]|[^\\\r\n])*?)\]\]",
    )
    .unwrap()
});

fn decode(s: &str) -> String {
    let mut out = String::new();
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\'
            && let Some(&next) = chars.peek()
        {
            match next {
                'n' => {
                    out.push('\n');
                    chars.next();
                    continue;
                }
                'r' => {
                    out.push('\r');
                    chars.next();
                    continue;
                }
                '\\' | ')' | ']' => {
                    out.push(next);
                    chars.next();
                    continue;
                }
                _ => {}
            }
        }
        out.push(c);
    }
    out
}
pub(super) fn valid(body: &str, name: &str) -> bool {
    !body.trim().is_empty()
        && body.chars().count() <= 4000
        && !name.trim().is_empty()
        && name.chars().count() <= 60
        && !name.chars().any(char::is_control)
}
fn line_breaks(source: &str) -> usize {
    let mut count = 0;
    let mut carriage_return = false;
    for c in source.chars() {
        if c == '\r' || (c == '\n' && !carriage_return) {
            count += 1;
        }
        carriage_return = c == '\r';
    }
    count
}
pub(super) fn parse(source: &str, plain: bool) -> Vec<Thread> {
    if !source.contains("[[comment(") {
        return Vec::new();
    }
    // Plain text has no code, HTML or links: only an escape keeps a record
    // literal there.
    let code: Vec<Range<usize>> = if plain {
        Vec::new()
    } else {
        parser(source)
            .into_offset_iter()
            .filter_map(|(event, range)| {
                matches!(
                    event,
                    pulldown_cmark::Event::Code(_)
                        | pulldown_cmark::Event::Html(_)
                        | pulldown_cmark::Event::InlineHtml(_)
                        | pulldown_cmark::Event::Start(
                            pulldown_cmark::Tag::CodeBlock(_)
                                | pulldown_cmark::Tag::HtmlBlock
                                | pulldown_cmark::Tag::Link { .. }
                                | pulldown_cmark::Tag::Image { .. }
                        )
                )
                .then_some(range)
            })
            .collect()
    };
    let mut threads: Vec<Thread> = Vec::new();
    for c in PATTERN.captures_iter(source) {
        let m = c.get(0).unwrap();
        let escaped = source[..m.start()]
            .chars()
            .rev()
            .take_while(|&c| c == '\\')
            .count()
            % 2
            == 1;
        if escaped
            || code.iter().any(|r| {
                r.contains(&m.start())
                    && !threads.iter().any(|t| t.from <= r.start && r.start < t.to)
            })
        {
            continue;
        }
        let name = decode(&c[1]).trim().to_string();
        let body = decode(&c[2]).trim().to_string();
        if !valid(&body, &name) {
            continue;
        }
        let message = MessageText { name, body };
        if let Some(t) = threads.last_mut() {
            let gap = &source[t.to..m.start()];
            if gap.chars().all(|c| matches!(c, ' ' | '\t' | '\r' | '\n')) && line_breaks(gap) <= 1 {
                t.to = m.end();
                t.messages.push(message);
                continue;
            }
        }
        threads.push(Thread {
            from: m.start(),
            to: m.end(),
            messages: vec![message],
        });
    }
    threads
}
