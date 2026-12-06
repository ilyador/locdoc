import { createContext, useContext, useEffect, useState } from "react";
import type * as Y from "yjs";
import { readWithPreview, decodeState } from "./api";
import type { Chapter } from "./chapters";
import { readHeadings } from "./read-headings";
import { documentFormat } from "./document-format";
import { documentDraftKey, previewDraftText } from "./drafts";
import { sharedToken, type Document, type Entry } from "./model";
import { documentReadPath } from "./offline-cache";
import { useRemote } from "./use-remote";

export type ChapterSource = { id: string; text: Y.Text | null };
export type ChapterTarget = {
  title: string;
  level: number;
  occurrence: number;
  count: number;
};

export const ChapterContext = createContext<{
  current: string | null;
  visible: boolean;
  source: ChapterSource | null;
  choose: (entry: Entry, target: ChapterTarget) => void;
} | null>(null);

async function readChapters(
  url: string,
  init: RequestInit,
  preview: (list: Chapter[]) => void,
) {
  const doc = await readWithPreview<Document>(url, init, async (cached) => {
    preview(await outline(url, cached, init.signal));
  });
  return outline(url, doc, init.signal);
}

async function outline(
  url: string,
  doc: Document,
  signal?: AbortSignal | null,
) {
  if (documentReadPath(doc.id) !== url) throw new Error("Document changed");
  const source =
    doc.edit && !doc.diskConflict
      ? await previewDraftText(
          await documentDraftKey(doc.owner, sharedToken, doc.id),
          () => decodeState(doc.state),
          doc.content,
          doc,
        )
      : doc.content;
  return readHeadings(source, documentFormat(doc.path), signal);
}

function sameHeading(a: Chapter, b: ChapterTarget | Chapter) {
  return a.title === b.title && a.level === b.level;
}

// Opening can merge a draft or receive newer edits. Resolve against the
// actual editor text, and refuse an ambiguous jump if duplicate counts changed.
export function resolveChapter(list: Chapter[], target: ChapterTarget) {
  const matches = list.filter((item) => sameHeading(item, target));
  return matches.length === target.count
    ? matches[target.occurrence]?.from
    : undefined;
}

export function useChapters(entry: Entry) {
  const context = useContext(ChapterContext);
  const selected = context?.current === entry.id;
  const visible = context?.visible;
  const text =
    context?.source?.id === entry.id ? context.source.text : undefined;
  const format = entry.format ?? documentFormat(entry.path);
  const [connection, setConnection] = useState(0);
  useEffect(() => {
    if (selected) return;
    const refresh = () => setConnection((value) => value + 1);
    window.addEventListener("online", refresh);
    return () => window.removeEventListener("online", refresh);
  }, [selected]);
  const remote = useRemote(
    entry.id && !selected ? documentReadPath(entry.id) : null,
    `${connection}:${entry.offlineVersion ?? entry.modified ?? 0}:${format}`,
    readChapters,
  );
  const [live, setLive] = useState<{
    text: Y.Text;
    format: string;
    list: Chapter[] | null;
  }>();
  useEffect(() => {
    if (!text) {
      setLive(undefined);
      return;
    }
    // Keep the rows in place during the drawer transition, but stop parsing
    // background edits until the reader can see the outline again.
    if (!visible) return;
    let request: AbortController | undefined;
    const update = () => {
      request = new AbortController();
      const { signal } = request;
      void readHeadings(text.toString(), format, signal).then(
        (list) => {
          if (!signal.aborted) setLive({ text, format, list });
        },
        () => {
          if (!signal.aborted) setLive({ text, format, list: null });
        },
      );
    };
    let timer: ReturnType<typeof setTimeout>;
    const changed = () => {
      request?.abort();
      clearTimeout(timer);
      timer = setTimeout(update, 160);
    };
    update();
    text.observe(changed);
    return () => {
      request?.abort();
      clearTimeout(timer);
      text.unobserve(changed);
    };
  }, [text, format, visible]);
  const current =
    live?.text === text && live?.format === format ? live : undefined;
  const list = (selected ? current?.list : remote.data) ?? null;
  return {
    chapters: list,
    error:
      remote.error ||
      (text === null || current?.list === null
        ? "Headings unavailable"
        : undefined),
    choose(chapter: Chapter) {
      const matches = list?.filter((item) => sameHeading(item, chapter)) ?? [];
      const occurrence = matches.indexOf(chapter);
      if (occurrence < 0) return;
      context?.choose(entry, {
        title: chapter.title,
        level: chapter.level,
        occurrence,
        count: matches.length,
      });
    },
  };
}
