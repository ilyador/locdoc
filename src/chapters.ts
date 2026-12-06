import type { SyntaxNode } from "@lezer/common";
import { commentParser, sourceComments, writingBlocks } from "./comment-syntax";
import type { DocumentFormat } from "./document-format";
import { fountainInlineParser, parseFountain } from "./fountain";
import { inkDeclarations, inkSource, withoutInkComments } from "./ink-source";
import { decodeMarkdownText } from "./markdown-media";

const markdown = commentParser.configure(writingBlocks);

// Keep source offsets so repeated titles and hidden annotations navigate to
// the same line the editor parsed. Labels are always plain text.
export type Chapter = { title: string; level: number; from: number };

function markdownLabel(
  node: SyntaxNode,
  read: (from: number, to: number) => string,
): string {
  if (/^(HeaderMark|EmphasisMark|StrikethroughMark|CodeMark)$/.test(node.name))
    return "";
  if (node.name === "Escape" || node.name === "Entity")
    return decodeMarkdownText(read(node.from, node.to));

  let from = node.from,
    to = node.to;
  if (
    node.name === "Link" ||
    node.name === "Image" ||
    node.name === "Autolink"
  ) {
    const marks = node.getChildren("LinkMark");
    // Preserve bare bracketed prose. For explicit links and images keep
    // just the label, including any emphasis inside it.
    if (
      marks.length > 2 ||
      node.getChild("LinkLabel") ||
      node.name === "Autolink"
    ) {
      from = marks[0].to;
      to = marks[1].from;
    }
  }
  let text = "";
  for (let child = node.firstChild; child; child = child.nextSibling) {
    if (child.from < from || child.to > to) continue;
    text += read(from, child.from) + markdownLabel(child, read);
    from = child.to;
  }
  return text + read(from, to);
}

// The comment layer also recognizes records swallowed by unfinished links
// and URLs. Walk its ranges once, in the same order as the heading text.
function visibleReader(source: string) {
  const records = sourceComments(source);
  let index = 0;
  return (from: number, to: number) => {
    let text = "";
    while (index < records.length && records[index].from < to) {
      const record = records[index];
      if (record.from > from) text += source.slice(from, record.from);
      from = Math.max(from, record.to);
      if (from >= to) return text;
      index++;
    }
    return text + source.slice(from, to);
  };
}

function fountainLabel(text: string) {
  if (!/[*_\\]/.test(text)) return text;
  // Match the preview's prefix so a scene name cannot start a Markdown block.
  const source = "x " + text;
  let label = "",
    from = 2;
  fountainInlineParser.parse(source).iterate({
    enter(node) {
      if (node.name !== "EmphasisMark" && node.name !== "Escape") return;
      label += source.slice(from, node.from);
      from = node.name === "Escape" ? node.from + 1 : node.to;
    },
  });
  return label + source.slice(from);
}

export function chapters(source: string, format: DocumentFormat): Chapter[] {
  const result: Chapter[] = [];
  function add(text: string, level: number, from: number) {
    const title = text.trim().replace(/\s+/g, " ");
    if (title) result.push({ title, level, from });
  }
  if (format === "markdown") {
    if (!source.includes("#")) return result;
    const read = visibleReader(source);
    markdown.parse(source).iterate({
      enter(node) {
        const heading = /^ATXHeading([1-6])$/.exec(node.name);
        if (!heading) return;
        const from = source.lastIndexOf("\n", node.from - 1) + 1;
        add(markdownLabel(node.node, read), Number(heading[1]), from);
        return false;
      },
    });
  } else if (format === "fountain") {
    let section = 0;
    for (const line of parseFountain(source).lines) {
      if (line.kind === "section" && line.prefix) {
        section = source
          .slice(line.prefix.from, line.prefix.to)
          .match(/^#+/)![0].length;
        add(fountainLabel(line.text), section, line.from);
      } else if (line.kind === "scene") {
        add(
          fountainLabel(line.text.replace(/#([\w.-]+)#\s*$/, "$1")),
          section + 1,
          line.from,
        );
      }
    }
  } else if (format === "ink") {
    const visible = withoutInkComments(inkSource(source));
    for (const { name, knot, from } of inkDeclarations(visible))
      add(name, knot ? 1 : 2, from);
  }
  return result;
}
