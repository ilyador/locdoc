//! Markdown as the editor reads it. The editor parses with `markdownLanguage`
//! of @codemirror/lang-markdown: CommonMark with GitHub's tables, task lists
//! and strikethrough, and subscript and superscript. Whatever the server must
//! judge as the editor does parses with this syntax: the images a document
//! previews and serves, which comment records are literal and where a new one
//! goes, and a link preview's excerpt. pulldown-cmark's other extensions read
//! some sources as another structure than the editor shows: a `---` or `+++`
//! block anywhere as metadata, `$…$` as math, `[^1]:` as a footnote, `[[…]]`
//! as a wikilink, a `: ` line under a paragraph as a definition, `{#id}` after
//! a heading as its attributes and `> [!NOTE]` as an alert. Both sides check
//! the cases in test/fixtures/media-references.json and
//! test/fixtures/file-comments.json.
use pulldown_cmark::{Options, Parser};

pub(super) const SYNTAX: Options = Options::ENABLE_TABLES
    .union(Options::ENABLE_TASKLISTS)
    .union(Options::ENABLE_STRIKETHROUGH)
    .union(Options::ENABLE_SUBSCRIPT)
    .union(Options::ENABLE_SUPERSCRIPT);

pub(super) fn parser(source: &str) -> Parser<'_> {
    Parser::new_ext(source, SYNTAX)
}

/// Whether the editor previews a media reference as a local file: a relative
/// path, never a URL with a scheme (`https:`, `data:` or a drive letter), an
/// absolute path or a fragment. `isLocalMediaPath` in src/markdown-media.ts
/// is the same rule; test/fixtures/media-references.json holds both.
pub(super) fn local_reference(reference: &str) -> bool {
    let scheme = reference.split_once(':').is_some_and(|(scheme, _)| {
        let mut characters = scheme.chars();
        characters
            .next()
            .is_some_and(|first| first.is_ascii_alphabetic())
            && characters.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-'))
    });
    !reference.is_empty() && !scheme && !reference.starts_with(['/', '#'])
}
#[derive(Clone, Copy)]
pub(super) enum Preview {
    Image,
    Csv,
    Link,
    Task,
    Literal,
}

pub(super) fn csv_path(path: &str) -> bool {
    path.as_bytes()
        .last_chunk::<4>()
        .is_some_and(|suffix| suffix.eq_ignore_ascii_case(b".csv"))
}

// Only an explicit link or image alone on its line embeds a local CSV.
// A casual link in prose must never publish the contents of a data file.
fn standalone(content: &str, range: &std::ops::Range<usize>) -> bool {
    !content[range.clone()].contains('\n')
        && content[..range.start]
            .chars()
            .rev()
            .take_while(|&c| c != '\n')
            .all(char::is_whitespace)
        && content[range.end..]
            .chars()
            .take_while(|&c| c != '\n')
            .all(char::is_whitespace)
}

pub(super) fn preview(content: &str, visit: impl FnMut(std::ops::Range<usize>, Preview, &str)) {
    walk(content, visit, |_| {});
}

/// Read references and previews with the same Markdown rules. All ordinary
/// image destinations count as references, even when the editor leaves them
/// literal. CSV content is served only for the standalone embeds it previews.
pub(super) fn walk(
    content: &str,
    mut visit: impl FnMut(std::ops::Range<usize>, Preview, &str),
    mut reference: impl FnMut(&str),
) {
    use pulldown_cmark::{Event, LinkType, Tag, TagEnd};
    let mut open: Vec<bool> = Vec::new();
    let mut table = false;
    for (event, range) in parser(content).into_offset_iter() {
        match event {
            Event::Start(Tag::Table(_)) => table = true,
            Event::End(TagEnd::Table) => table = false,
            Event::Start(Tag::Link {
                link_type,
                dest_url,
                ..
            }) => {
                let inline = link_type == LinkType::Inline;
                if !open.contains(&true) {
                    if inline
                        && !table
                        && csv_path(&dest_url)
                        && local_reference(&dest_url)
                        && standalone(content, &range)
                    {
                        reference(&dest_url);
                        visit(range, Preview::Csv, &dest_url);
                    } else {
                        visit(range, Preview::Link, &dest_url);
                    }
                }
                open.push(inline);
            }
            Event::Start(Tag::Image {
                link_type,
                dest_url,
                ..
            }) => {
                let local = local_reference(&dest_url);
                let csv = local && csv_path(&dest_url);
                let shown = link_type == LinkType::Inline
                    && !open.contains(&true)
                    && local
                    && (!csv || (!table && standalone(content, &range)));
                if !csv || shown {
                    reference(&dest_url);
                }
                if shown {
                    visit(
                        range,
                        if csv { Preview::Csv } else { Preview::Image },
                        &dest_url,
                    );
                }
                open.push(shown);
            }
            Event::TaskListMarker(done) => {
                visit(range, Preview::Task, if done { "x" } else { " " })
            }
            Event::Start(Tag::CodeBlock(_) | Tag::HtmlBlock) => visit(range, Preview::Literal, ""),
            Event::End(TagEnd::Link | TagEnd::Image) => {
                open.pop();
            }
            _ => {}
        }
    }
}
