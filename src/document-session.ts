import * as Y from "yjs";
import { tableSelection } from "./markdown-table.ts";
import { DraftJournal } from "./drafts.ts";
import type { WebsocketProvider } from "y-websocket";

export type Insertion = { start: Y.RelativePosition; end: Y.RelativePosition };
export function captureInsertion(
  ydoc: Y.Doc,
  from?: number,
  to?: number,
): Insertion {
  const text = ydoc.getText("content");
  return {
    start: Y.createRelativePositionFromTypeIndex(text, from ?? text.length),
    end: Y.createRelativePositionFromTypeIndex(text, to ?? from ?? text.length),
  };
}
function insertionRange(ydoc: Y.Doc, position: Insertion) {
  const text = ydoc.getText("content");
  const start = Y.createAbsolutePositionFromRelativePosition(
    position.start,
    ydoc,
  );
  const end = Y.createAbsolutePositionFromRelativePosition(position.end, ydoc);
  const from = start?.type === text ? start.index : text.length;
  const to = end?.type === text ? Math.max(from, end.index) : from;
  return { from, to };
}
export function insertAttachment(
  ydoc: Y.Doc,
  position: Insertion,
  markdown: string,
) {
  const text = ydoc.getText("content");
  const { from, to } = insertionRange(ydoc, position);
  ydoc.transact(() => {
    text.delete(from, to - from);
    text.insert(from, markdown);
  });
}
// Capture the intended cell before sending bytes. A relative selection moves
// with edits, but can also collapse into the next row when its row is removed.
export function prepareAttachment(ydoc: Y.Doc, position: Insertion) {
  const text = ydoc.getText("content");
  function target() {
    const { from, to } = insertionRange(ydoc, position);
    const source = text.toString();
    const cell = tableSelection(source, from, to);
    return (
      cell && {
        replace: cell.replace,
        column: cell.column,
        boundary: Y.createRelativePositionFromTypeIndex(text, cell.boundary),
        selected: source.slice(from, to),
      }
    );
  }
  const original = target();
  return (markdown: string) => {
    const current = target();
    if (!original && !current) {
      insertAttachment(ydoc, position, `\n${markdown}\n`);
      return;
    }
    const changes =
      original &&
      current &&
      original.column === current.column &&
      Y.compareRelativePositions(original.boundary, current.boundary)
        ? current.replace(markdown, original.selected !== current.selected)
        : null;
    if (!changes)
      throw new Error(
        "The table changed during upload. Choose the cell again to insert the attachment.",
      );
    ydoc.transact(() => {
      for (const { from, to, insert } of changes.slice().reverse()) {
        if (to > from) text.delete(from, to - from);
        if (insert) text.insert(from, insert);
      }
    });
  };
}

export type DocumentSession = ReturnType<typeof documentSession>;
export function documentSession(
  id: string,
  ydoc: Y.Doc,
  provider: WebsocketProvider,
  drafts: DraftJournal,
) {
  let references = 1;
  let disposed = false;
  const release = () => {
    references--;
    if (references) return;
    // Give an in-flight upload time to persist online; offline drafts have
    // already been journaled and can safely outlive this provider.
    const retire = async () => {
      if (disposed || references) return;
      try {
        await drafts.flush();
      } catch {
        setTimeout(() => void retire(), 1000);
        return;
      }
      // A retained upload or a newer local edit may arrive while IndexedDB is
      // committing. Recheck ownership and durability after that asynchronous
      // boundary before destroying the only live copy of the document.
      if (disposed || references) return;
      if (drafts.pending && !drafts.stored) {
        setTimeout(() => void retire(), 0);
        return;
      }
      disposed = true;
      drafts.dispose();
      provider.destroy();
      ydoc.destroy();
    };
    setTimeout(
      () => void retire(),
      provider.wsconnected && drafts.pending ? 3000 : 0,
    );
  };
  return {
    id,
    ydoc,
    provider,
    drafts,
    retain() {
      if (disposed) throw new Error("The document has closed.");
      references++;
      return release;
    },
    leave() {
      provider.awareness.setLocalState(null);
      release();
    },
  };
}
