import { inkSupport } from "./ink-preview";
import {
  EditorState,
  Prec,
  RangeSet,
  StateField,
  countColumn,
  type EditorStateConfig,
} from "@codemirror/state";
import {
  EditorView,
  Decoration,
  BlockWrapper,
  ViewPlugin,
  placeholder,
  type DecorationSet,
  type ViewUpdate,
} from "@codemirror/view";
import { markdown, markdownLanguage } from "@codemirror/lang-markdown";
import {
  ensureSyntaxTree,
  syntaxTree,
  HighlightStyle,
} from "@codemirror/language";
import { highlightTree, tags } from "@lezer/highlight";
import { commentMarkdown, writingBlocks } from "./comment-syntax";
import {
  commentSplitLine,
  hiddenAfter,
  sameSourceComments,
  shownLines,
  sourceCommentRanges,
  visibleTextRanges,
} from "./editor-comments";
import { previewSelection, userEngagement } from "./editor-engagement";
import { inlineLink } from "./markdown-inline";
import { documentFormat } from "./document-format";
import { previewRanges, type PreviewRange } from "./preview-ranges";
import { fountainPreview } from "./fountain-preview";
import { fountainSpeakerCompletion } from "./fountain-completion";
import { emphasisContentRange } from "./emphasis-range";
import { tableExit } from "./table-exit";
import { sortTable, tableOrders } from "./markdown-table-widget";
import { parseMarkdownTable } from "./markdown-table";
import {
  InlineMediaWidget,
  MediaWidget,
  TableWidget,
  TaskWidget,
  mediaUrl,
} from "./markdown-widgets";
import { CsvWidget } from "./csv-widget";
import { csvReference, mediaPreview, previewedImage } from "./markdown-media";
import { plainTextSupport } from "./plain-text";
import { orderedListNumbers } from "./list-numbers";
import { directionSyntax, markdownDirectionSyntax } from "./text-direction";
import type { Entry } from "./model";

// Solarized II, from the owner's Ulysses theme. Dark variants keep its hues
// while meeting contrast on Locdoc's existing charcoal writing surface.
const writingHighlight = HighlightStyle.define([
  {
    tag: tags.heading,
    color: "var(--syntax-heading)",
    textDecoration: "none",
  },
  { tag: tags.strong, color: "var(--text)", fontWeight: "700" },
  { tag: tags.emphasis, color: "var(--secondary)", fontStyle: "italic" },
  { tag: [tags.monospace, tags.string], color: "var(--syntax-code)" },
  { tag: [tags.link, tags.url, tags.quote], color: "var(--syntax-teal)" },
  { tag: [tags.processingInstruction, tags.comment], color: "var(--muted)" },
  {
    tag: tags.strikethrough,
    color: "var(--syntax-delete)",
    textDecoration: "line-through",
  },
  { tag: tags.keyword, color: "var(--syntax-violet)" },
  { tag: [tags.number, tags.bool], color: "var(--syntax-amber)" },
  { tag: tags.meta, color: "var(--syntax-mark)" },
]);

const syntaxMarks = new Map<string, Decoration>();

function syntaxColors(state: EditorState, ranges: readonly PreviewRange[]) {
  const marks: ReturnType<Decoration["range"]>[] = [];
  const tree = syntaxTree(state);
  for (const { from, to } of ranges)
    highlightTree(
      tree,
      writingHighlight,
      (start, end, className) => {
        let mark = syntaxMarks.get(className);
        if (!mark) {
          mark = Decoration.mark({ class: className });
          syntaxMarks.set(className, mark);
        }
        marks.push(mark.range(start, end));
      },
      from,
      to,
    );
  return Decoration.set(marks, true);
}

// Hidden delimiters split each list row into several visible ranges. Color
// the whole neighborhood in one tree walk, then reuse it as the pane moves.
// Exceptionally long lines retain CodeMirror's bounded visible ranges.
const syntaxMargin = 8192;
const markdownColors = Prec.high(
  ViewPlugin.fromClass(
    class {
      tree: ReturnType<typeof syntaxTree>;
      coverage: PreviewRange | null = null;
      decorations: DecorationSet = Decoration.none;
      constructor(view: EditorView) {
        this.tree = syntaxTree(view.state);
        this.rebuild(view);
      }
      update({ view, docChanged, viewportChanged }: ViewUpdate) {
        const tree = syntaxTree(view.state);
        const coverage = this.coverage;
        if (
          tree === this.tree &&
          !docChanged &&
          (!viewportChanged ||
            (coverage &&
              view.visibleRanges.every(
                ({ from, to }) => from >= coverage.from && to <= coverage.to,
              )))
        )
          return;
        this.tree = tree;
        this.rebuild(view);
      }
      rebuild(view: EditorView) {
        const visible = view.visibleRanges;
        const from = visible[0]?.from ?? 0;
        const to = visible.at(-1)?.to ?? 0;
        this.coverage =
          to - from > 4 * syntaxMargin
            ? null
            : {
                from: Math.max(0, from - syntaxMargin),
                to: Math.min(view.state.doc.length, to + syntaxMargin),
              };
        this.decorations = syntaxColors(
          view.state,
          this.coverage ? [this.coverage] : visible,
        );
      }
    },
    { decorations: (plugin) => plugin.decorations },
  ),
);

export function livePreview(
  id: string,
  token?: string,
  path = "",
  entries: Entry[] = [],
) {
  function build(state: EditorState, ranges: PreviewRange[]) {
    const decorations: ReturnType<Decoration["range"]>[] = [];
    const images: ReturnType<Decoration["range"]>[] = [];
    const tables: ReturnType<Decoration["range"]>[] = [];
    // Read-only views, and editors the user has not engaged with yet, reveal
    // no source: every line renders as if no selection touched it.
    const selection = previewSelection(state);
    const active = selection.map((r) => ({
      from: state.doc.lineAt(r.from).from,
      to: state.doc.lineAt(r.to).to,
    }));
    // A record on a line of its own shows the next line's text in its line
    // (editor-comments.ts). Both lines reveal their source as that one line.
    const shown = shownLines(state);
    const inactive = (from: number, to = from) => {
      if (shown.at.size) {
        from = shown.at.get(state.doc.lineAt(from).from) ?? from;
        const line = shown.of.get(state.doc.lineAt(to).from);
        if (line !== undefined) to = state.doc.lineAt(line).to;
      }
      return !active.some((r) => from <= r.to && to >= r.from);
    };
    // Line styles are placed last, at the line their text shows in.
    const lineStyles: { at: number; style: Decoration }[] = [];
    const lineStyle = (at: number, style: Decoration) =>
      lineStyles.push({ at, style });
    const blockStarts = new Set<number>();
    // Inline media reveals its source only when a selection touches it, so
    // writing elsewhere on a long line keeps the picture in place.
    const touched = (from: number, to: number) =>
      selection.some((r) => r.from <= to && r.to >= from);
    const codeLines = new Set<number>();
    const tableLines = new Set<number>();
    const quoteLines = new Set<number>();
    const blockEnds = new Set<number>();
    const listPrefixes = new Map<number, { content: number; indent: string }>();
    for (const range of ranges)
      syntaxTree(state).iterate({
        from: range.from,
        to: range.to,
        enter(n) {
          const { name, from, to } = n;
          if (name === "LocdocComment") return false;
          if (name === "Link" || name === "Image") {
            const csv = csvReference((a, b) => state.sliceDoc(a, b), n.node);
            if (csv) {
              const line = state.doc.lineAt(from);
              if (
                to <= line.to &&
                !state.sliceDoc(line.from, from).trim() &&
                !visibleTextRanges(state, to, line.to).some((r) =>
                  state.sliceDoc(r.from, r.to).trim(),
                )
              ) {
                const end = hiddenAfter(state, line.to);
                if (inactive(line.from, end)) {
                  blockStarts.add(line.from);
                  decorations.push(
                    Decoration.replace({
                      widget: new CsvWidget(
                        mediaUrl(id, csv.path, token),
                        csv.label,
                        !state.readOnly,
                      ),
                      block: true,
                    }).range(line.from, end),
                  );
                }
                return false;
              }
            }
          }
          if (name === "Image") {
            const image = previewedImage(
              (a, b) => state.sliceDoc(a, b),
              n.node,
            );
            if (!image) return;
            const line = state.doc.lineAt(from);
            const src = mediaUrl(id, image.path, token);
            if (
              from === line.from &&
              to <= line.to &&
              !visibleTextRanges(state, to, line.to).some((range) =>
                state.sliceDoc(range.from, range.to).trim(),
              )
            ) {
              // The figure also covers records hidden right after it.
              const end = hiddenAfter(state, line.to);
              if (!inactive(line.from, end)) return;
              blockStarts.add(line.from);
              decorations.push(
                Decoration.replace({
                  widget: new MediaWidget(src, image.alt, image.title),
                  block: true,
                }).range(line.from, end),
              );
              return false;
            }
            images.push(inlineImage.range(from, to));
            if (touched(from, to)) return;
            decorations.push(
              Decoration.replace({
                widget: new InlineMediaWidget(src, image.alt, image.title),
              }).range(from, to),
            );
            return false;
          }
          if (name === "Table") {
            // The widget also covers records hidden right after the table.
            const end = hiddenAfter(state, to);
            const source = state.sliceDoc(from, to);
            if (parseMarkdownTable(source, from)) {
              tables.push(tableRange.range(from, to));
              for (
                let line = state.doc.lineAt(from).number;
                line <= state.doc.lineAt(to).number;
                line++
              )
                tableLines.add(line);
              blockStarts.add(state.doc.lineAt(from).from);
              decorations.push(
                Decoration.replace({
                  widget: new TableWidget(
                    source,
                    !state.readOnly,
                    path,
                    entries,
                    id,
                    token,
                    state.field(tableOrders).get(from) ?? null,
                  ),
                  block: true,
                }).range(from, end),
              );
              return false;
            }
          }
          if (/^(FencedCode|CodeBlock)$/.test(name)) {
            for (let pos = from; pos <= to;) {
              const line = state.doc.lineAt(pos);
              codeLines.add(line.number);
              lineStyle(line.from, Decoration.line({ class: "md-code-line" }));
              if (line.to >= to) break;
              pos = line.to + 1;
            }
          }
          // A list item ends at its last line with visible text, not at
          // records that continue it.
          if (name === "ListItem" || name === "Task") {
            let line = state.doc.lineAt(Math.max(from, to - 1));
            while (
              line.from > from &&
              !visibleTextRanges(state, line.from, line.to).some((range) =>
                state.sliceDoc(range.from, range.to).trim(),
              )
            )
              line = state.doc.lineAt(line.from - 1);
            blockEnds.add(line.from);
          }
          if (name === "Paragraph") {
            let list = n.node.parent;
            while (list && list.name !== "ListItem") list = list.parent;
            // Enter creates a visible text block even without a blank Markdown
            // line. Keep list continuations together and natural wrapping intact.
            for (let pos = list ? Math.max(from, to - 1) : from; pos < to;) {
              const line = state.doc.lineAt(pos);
              if (
                visibleTextRanges(state, line.from, line.to).some((range) =>
                  state.sliceDoc(range.from, range.to).trim(),
                )
              )
                blockEnds.add(line.from);
              pos = line.to + 1;
            }
          }
          const heading = name.match(/^ATXHeading(\d)$/);
          if (heading)
            lineStyle(
              state.doc.lineAt(from).from,
              Decoration.line({ class: `md-h${heading[1]}` }),
            );
          if (name === "HorizontalRule" && inactive(from, to))
            lineStyle(
              state.doc.lineAt(from).from,
              Decoration.line({ class: "md-rule" }),
            );
          if (name === "StrongEmphasis" || name === "Emphasis") {
            const content = emphasisContentRange(n);
            decorations.push(
              Decoration.mark({
                class: name === "StrongEmphasis" ? "md-strong" : "md-em",
              }).range(content.from, content.to),
            );
          }
          if (name === "InlineCode")
            decorations.push(
              Decoration.mark({ class: "md-inline-code" }).range(from, to),
            );
          if (name === "Strikethrough")
            decorations.push(
              Decoration.mark({ class: "md-strike" }).range(from, to),
            );
          // Every line of a quote is quoted, its lazy continuations too.
          if (name === "Blockquote")
            for (
              let line = state.doc.lineAt(from).number;
              line <= state.doc.lineAt(Math.max(from, to - 1)).number;
              line++
            )
              quoteLines.add(line);
          if (name === "ListItem") {
            const mark = n.node.getChild("ListMark");
            if (mark) {
              const line = state.doc.lineAt(from);
              const task = n.node.getChild("Task")?.getChild("TaskMarker");
              const end = task?.to ?? mark.to;
              const spaces =
                state.sliceDoc(end, line.to).match(/^[\t ]*/)?.[0] ?? "";
              const content = end + spaces.length;
              const indent = task
                ? `calc(${countColumn(state.sliceDoc(line.from, mark.from) + spaces, state.tabSize)}ch + 28px)`
                : `${countColumn(state.sliceDoc(line.from, content), state.tabSize)}ch`;
              listPrefixes.set(line.from, { content, indent });
            }
          }
          if (
            [
              "HeaderMark",
              "EmphasisMark",
              "CodeMark",
              "StrikethroughMark",
              "QuoteMark",
            ].includes(name) &&
            inactive(from, to) &&
            !codeLines.has(state.doc.lineAt(from).number)
          ) {
            const end =
              name === "HeaderMark" && state.sliceDoc(to, to + 1) === " "
                ? to + 1
                : to;
            decorations.push(Decoration.replace({}).range(from, end));
          }
          if (name === "TaskMarker") {
            const line = state.doc.lineAt(from);
            const marker = n.node.parent?.parent?.getChild("ListMark");
            const checked =
              state.sliceDoc(from + 1, from + 2).toLowerCase() === "x";
            lineStyle(
              line.from,
              Decoration.line({ class: checked ? "md-task done" : "md-task" }),
            );
            if (marker)
              decorations.push(Decoration.replace({}).range(marker.from, from));
            decorations.push(
              Decoration.replace({
                widget: new TaskWidget(
                  checked,
                  !state.readOnly,
                  state.sliceDoc(to, line.to).trim(),
                ),
              }).range(from, to),
            );
          }
          if (name === "Link" || name === "Autolink" || name === "URL") {
            const link = inlineLink(
              (from, to) => state.sliceDoc(from, to),
              n.node,
              path,
              entries,
            );
            if (!link) {
              // Markdown parses the inner [text] of [[text]] as a shortcut
              // link. Keep this literal bracketed prose in one consistent ink.
              if (
                name === "Link" &&
                state.sliceDoc(Math.max(0, from - 1), from) === "[" &&
                state.sliceDoc(to, to + 1) === "]"
              )
                decorations.push(
                  Decoration.mark({ class: "md-literal-brackets" }).range(
                    from - 1,
                    to + 1,
                  ),
                );
              return;
            }
            const { href, from: labelFrom, to: labelTo } = link;
            if (labelTo > labelFrom)
              decorations.push(
                Decoration.mark({
                  tagName: "a",
                  class: "md-link",
                  attributes: {
                    href,
                    "data-link-url": href,
                    "data-link-label": link.label,
                  },
                }).range(labelFrom, labelTo),
              );
            if (inactive(from, to) && name !== "URL") {
              if (from < labelFrom)
                decorations.push(Decoration.replace({}).range(from, labelFrom));
              if (labelTo < to)
                decorations.push(Decoration.replace({}).range(labelTo, to));
            }
            if (name !== "URL") return false;
          }
        },
      });
    // The record's line shows the next line's text with its styles, in place
    // of its own, unless a figure or table replaces that next line.
    const displayedAt = (at: number) =>
      blockStarts.has(at) ? at : (shown.at.get(at) ?? at);
    // Code and tables inside a quote keep their own presentation.
    for (const line of quoteLines)
      if (!codeLines.has(line) && !tableLines.has(line))
        lineStyle(
          state.doc.line(line).from,
          Decoration.line({ class: "md-quote" }),
        );
    for (const from of blockEnds)
      lineStyle(from, Decoration.line({ class: "md-block-end" }));
    for (const [from, { content, indent }] of listPrefixes) {
      // CodeMirror measures ordinary list rows directly, like prose.
      decorations.push(
        Decoration.line({
          class: "md-list",
          attributes: { style: `--list-indent: ${indent}` },
        }).range(displayedAt(from)),
      );
      decorations.push(
        Decoration.mark({ class: "md-list-prefix" }).range(from, content),
      );
    }
    for (const { at, style } of lineStyles) {
      const line = shown.of.get(at);
      if (line === undefined || blockStarts.has(line))
        decorations.push(style.range(displayedAt(at)));
    }
    return {
      decorations,
      tables,
      images,
    };
  }
  function create(state: EditorState) {
    const ranges = [{ from: 0, to: state.doc.length }];
    const value = build(state, ranges);
    return {
      decorations: Decoration.set(value.decorations, true),
      images: Decoration.set(value.images, true),
      tables: Decoration.set(value.tables, true),
    };
  }
  const field = StateField.define<ReturnType<typeof create>>({
    create,
    update(value, tr) {
      if (tr.reconfigured) return create(tr.state);
      const sorted = tr.effects.flatMap((e) =>
        e.is(sortTable) ? [{ from: e.value.at, to: e.value.at }] : [],
      );
      if (
        !tr.docChanged &&
        !sorted.length &&
        previewLines(tr.state) === previewLines(tr.startState) &&
        touchedImages(tr.state, value.images) ===
          touchedImages(tr.startState, value.images) &&
        syntaxTree(tr.state) === syntaxTree(tr.startState)
      )
        return value;
      // A new, removed or reinterpreted comment can change which lines show
      // their text in another line, and which lines have visible text at all:
      // then everything parsed so far is previewed again.
      const reread =
        tr.docChanged &&
        !sameSourceComments(
          sourceCommentRanges(tr.startState),
          sourceCommentRanges(tr.state),
          tr.changes,
        );
      let decorations = value.decorations.map(tr.changes);
      let images = value.images.map(tr.changes);
      let tables = value.tables.map(tr.changes);
      const ranges = reread
        ? [{ from: 0, to: tr.state.doc.lineAt(syntaxTree(tr.state).length).to }]
        : previewRanges(tr, sorted);
      // Range-limited filtering keeps untouched branches and block widgets,
      // including those outside the viewport, intact during editing/scrolling.
      for (const { from, to } of ranges) {
        const keep = (a: number, b: number) => b < from || a > to;
        decorations = decorations.update({
          filterFrom: from,
          filterTo: to,
          filter: keep,
        });
        tables = tables.update({
          filterFrom: from,
          filterTo: to,
          filter: keep,
        });
        images = images.update({
          filterFrom: from,
          filterTo: to,
          filter: keep,
        });
      }
      const fresh = build(tr.state, ranges);
      return {
        decorations: decorations.update({ add: fresh.decorations, sort: true }),
        images: images.update({ add: fresh.images, sort: true }),
        tables: tables.update({ add: fresh.tables, sort: true }),
      };
    },
    provide: (f) => [
      EditorView.decorations.from(f, (value) => value.decorations),
      tableExit((view) => view.state.field(f).decorations),
      EditorView.atomicRanges.of((view) => view.state.field(f).tables),
      // Arrow keys skip the grid. A single Backspace/Delete beside it must
      // never remove the entire atomic block or one of its hidden delimiters.
      EditorState.changeFilter.of((tr) => {
        if (
          !tr.docChanged ||
          tr.isUserEvent("input.table") ||
          !(tr.isUserEvent("delete") || tr.isUserEvent("input")) ||
          tr.startState.selection.ranges.some((r) => !r.empty)
        )
          return true;
        const tables = tr.startState.field(f).tables;
        let safe = true;
        tr.changes.iterChangedRanges((a, b) =>
          tables.between(a, b, (from, to) => {
            if (a < to && b > from) safe = false;
          }),
        );
        return safe;
      }),
      EditorView.blockWrappers.compute([f, commentSplitLine], (state) => {
        // A conversation inside a list item splits its rendered line in two.
        // Only that item needs a wrapper to share its inset across fragments.
        const split = state.facet(commentSplitLine);
        if (split === null) return RangeSet.empty;
        const from = shownLines(state).at.get(split) ?? split;
        let style: string | undefined;
        state.field(f).decorations.between(from, from, (at, _to, mark) => {
          if (at === from && mark.spec.class === "md-list")
            style = mark.spec.attributes?.style;
        });
        return style
          ? BlockWrapper.set([
              BlockWrapper.create({
                tagName: "div",
                attributes: { class: "md-list", style },
              }).range(from, state.doc.lineAt(split).to),
            ])
          : RangeSet.empty;
      }),
    ],
  });
  return [userEngagement, tableOrders, field, mediaPreview.of(true)];
}

// The extent of every rendered-inline image, kept to notice when a selection
// starts or stops touching one without moving to another line.
const inlineImage = Decoration.mark({});
const tableRange = Decoration.mark({});

function touchedImages(state: EditorState, images: DecorationSet) {
  const touched: number[] = [];
  for (const range of previewSelection(state))
    images.between(range.from, range.to, (from) => {
      touched.push(from);
    });
  return touched.join(",");
}

function previewLines(state: EditorState) {
  return previewSelection(state)
    .map(
      (range) =>
        `${state.doc.lineAt(range.from).number}:${state.doc.lineAt(range.to).number}`,
    )
    .join(",");
}

// Sidebar metadata refreshes must not replace the parser and discard its tree.
// Only # starts a heading in the writing view. Comment/source validation keeps
// CommonMark's structure so annotations remain safe in other Markdown editors.
export const markdownWriting = markdown({
  base: markdownLanguage,
  extensions: [commentMarkdown, writingBlocks],
});
const markdownSupport = [
  markdownWriting,
  orderedListNumbers,
  markdownColors,
  EditorView.styleModule.of(writingHighlight.module!),
  directionSyntax.of(markdownDirectionSyntax),
];

// CodeMirror otherwise opens with about 3,000 characters parsed. On a quick
// scroll the idle parser then catches up in visible batches, changing line
// heights under the reader. Start with more of the preview ready while
// keeping a time and size limit for very large or complex documents.
export function createDocumentPreviewState({
  path = "",
  ...config
}: EditorStateConfig & { path?: string }) {
  const state = EditorState.create(config);
  if (documentFormat(path) !== "markdown") return state;
  const end = Math.min(state.doc.length, 64 * 1024);
  if (syntaxTree(state).length >= end || !ensureSyntaxTree(state, end, 35))
    return state;
  return state.update().state;
}

export function documentPreview(
  id: string,
  token?: string,
  path = "",
  entries: Entry[] = [],
) {
  const format = documentFormat(path);
  if (format === "text") return plainTextSupport;
  if (format === "ink") return inkSupport;
  const fountain = format === "fountain";
  return [
    fountain
      ? [fountainPreview(id), fountainSpeakerCompletion()]
      : [markdownSupport, livePreview(id, token, path, entries)],
    EditorView.editorAttributes.of({
      class: fountain ? "fountain-editor" : "",
    }),
    placeholder(
      fountain
        ? "INT. A NEW SCENE - DAY"
        : "Start writing. Use Markdown to make it yours.",
    ),
    EditorView.contentAttributes.of({
      "aria-label": fountain ? "Fountain screenplay" : "Markdown document",
    }),
  ];
}
