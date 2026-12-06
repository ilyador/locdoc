import { chapters } from "./chapters";
import type { DocumentFormat } from "./document-format";

self.onmessage = (
  event: MessageEvent<{ source: string; format: DocumentFormat }>,
) => {
  self.postMessage(chapters(event.data.source, event.data.format));
};
