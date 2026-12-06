import { chapters, type Chapter } from "./chapters";
import type { DocumentFormat } from "./document-format";

export async function readHeadings(
  source: string,
  format: DocumentFormat,
  signal?: AbortSignal | null,
): Promise<Chapter[]> {
  signal?.throwIfAborted();
  if (
    format === "text" ||
    source.length < 32_768 ||
    typeof Worker === "undefined"
  )
    return chapters(source, format);

  // Each large parse belongs to one expanded file. Aborting a superseded
  // read stops its CPU work immediately, even halfway through Markdown.
  const worker = new Worker(new URL("./chapter-worker.ts", import.meta.url), {
    type: "module",
  });
  let cancel: (() => void) | undefined;
  try {
    return await new Promise<Chapter[]>((resolve, reject) => {
      cancel = () => reject(signal?.reason);
      signal?.addEventListener("abort", cancel, { once: true });
      worker.onmessage = (event: MessageEvent<Chapter[]>) =>
        resolve(event.data);
      worker.onerror = worker.onmessageerror = () =>
        reject(new Error("Headings unavailable"));
      worker.postMessage({ source, format });
    });
  } finally {
    if (cancel) signal?.removeEventListener("abort", cancel);
    worker.terminate();
  }
}
