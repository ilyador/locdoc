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
    Link,
    Task,
    Literal,
}

/// The media references of Markdown source that the editor previews: inline
/// images with a local destination, outside tables and inline links
/// (`[label](destination)`), and not part of the description of an image it
/// previews. Reference-style and linked images stay source text there.
/// `previewedImage` in src/markdown-media.ts is the same rule, and
/// test/fixtures/media-references.json holds both. The source is parsed as
/// `Store::references` parses it, so each is a reference the document serves.
pub(super) fn preview(content: &str, mut visit: impl FnMut(std::ops::Range<usize>, Preview, &str)) {
    use pulldown_cmark::{Event, LinkType, Tag, TagEnd};
    // Whether each open table, link or image keeps the images inside it from
    // previewing, as a table, an inline link and a previewed image do.
    let mut open: Vec<bool> = Vec::new();
    for (event, range) in parser(content).into_offset_iter() {
        match event {
            Event::Start(Tag::Table(_)) => open.push(true),
            Event::Start(Tag::Link {
                link_type,
                dest_url,
                ..
            }) => {
                if !open.contains(&true) {
                    visit(range, Preview::Link, &dest_url);
                }
                open.push(link_type == LinkType::Inline);
            }
            Event::TaskListMarker(done) => {
                visit(range, Preview::Task, if done { "x" } else { " " })
            }
            Event::Start(Tag::CodeBlock(_) | Tag::HtmlBlock) => visit(range, Preview::Literal, ""),
            Event::Start(Tag::Image {
                link_type,
                dest_url,
                ..
            }) => {
                let shown = link_type == LinkType::Inline
                    && !open.contains(&true)
                    && local_reference(&dest_url);
                if shown {
                    visit(range, Preview::Image, &dest_url);
                }
                open.push(shown);
            }
            Event::End(TagEnd::Table | TagEnd::Link | TagEnd::Image) => {
                open.pop();
            }
            _ => {}
        }
    }
}
