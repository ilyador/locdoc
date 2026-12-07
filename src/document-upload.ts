import type { Dispatch, RefObject, SetStateAction } from "react";
import * as Y from "yjs";
import { api } from "./api";
import { documentFormat } from "./document-format";
import {
  captureInsertion,
  prepareAttachment,
  type DocumentSession,
} from "./document-session";
import type { EditorHandle } from "./editor-types";
import type { Document } from "./model";

// The upload belongs to the session that started it. Its result is inserted
// there and never into a document opened while the request was running.
export async function uploadAttachment(
  file: File,
  {
    doc,
    session: origin,
    editor,
    accessQuery,
    setDoc,
    tell,
  }: {
    doc: Document | null;
    session: DocumentSession | null;
    editor: RefObject<EditorHandle | null>;
    accessQuery: string;
    setDoc: Dispatch<SetStateAction<Document | null>>;
    tell: (message: string) => void;
  },
) {
  if (!doc?.edit || !origin || origin.id !== doc.id) return;
  // Only Markdown renders media; plain text and Fountain keep it literal.
  if (documentFormat(doc.path) !== "markdown")
    throw new Error("Use a Markdown document for images and videos.");
  const video = file.type.startsWith("video/");
  if (file.size > (video ? 20 : 5) * 1e6)
    throw new Error(
      video
        ? "Videos must be 20 MB or smaller."
        : "Images must be 5 MB or smaller.",
    );
  const data = new FormData();
  data.append("file", file);
  const anchor = editor.current?.selection().anchor;
  const position = anchor
    ? {
        start: Y.createRelativePositionFromJSON(anchor.start),
        end: Y.createRelativePositionFromJSON(anchor.end),
      }
    : captureInsertion(origin.ydoc);
  const insert = prepareAttachment(origin.ydoc, position);
  const release = origin.retain();
  try {
    const result = await api<{ path: string; usage: number; queued?: boolean }>(
      `/api/docs/${origin.id}/upload${accessQuery}`,
      {
        method: "POST",
        headers: { "X-Locdoc-Usage": String(doc.usage) },
        body: data,
      },
    );
    const alt = file.name.replace(/[\\\[\]<>\r\n]/g, "");
    insert(`![${alt}](${result.path})`);
    await origin.drafts.flush();
    setDoc((d) => (d?.id === origin.id ? { ...d, usage: result.usage } : d));
    tell(
      result.queued
        ? `${video ? "Video" : "Image"} stored. It will sync when connected.`
        : `${video ? "Video" : "Image"} saved to ${doc.path}.`,
    );
  } finally {
    release();
  }
}
