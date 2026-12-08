import { useEffect, useRef, useState, type ReactNode } from "react";
import { workspaceStorageKey } from "./workspace";
import { useDesktopTabs } from "./desktop-tabs";

const key = (count: number) => workspaceStorageKey("paneWidths") + "." + count;
const equal = (count: number) => Array.from({ length: count }, () => 1 / count);
function widths(count: number) {
  try {
    const saved = JSON.parse(
      window.sessionStorage.getItem(key(count)) || "null",
    );
    if (
      Array.isArray(saved) &&
      saved.length === count &&
      saved.every((n) => Number.isFinite(n) && n > 0) &&
      Math.abs(saved.reduce((a, b) => a + b, 0) - 1) < 0.00001
    )
      return saved as number[];
  } catch {
    /* Private windows can refuse storage. */
  }
  return equal(count);
}

// Keep the document children at the same React depth even when the first
// split opens or the last split closes. A resize only changes grid tracks.
export function DocumentDeck({
  count,
  children,
}: {
  count: number;
  children: ReactNode;
}) {
  const desktop = useDesktopTabs();
  const deck = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState(Infinity);
  const [preferred, setSaved] = useState(() => widths(count));
  if (preferred.length !== count) setSaved(widths(count));
  useEffect(() => {
    if (count < 2) return;
    const node = deck.current!;
    const measure = () => setSize(node.clientWidth || Infinity);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [count]);
  const split = desktop && size >= 230 * count;
  // A wide window can save a ratio that would squeeze a column after a
  // resize. Borrow space from the wider panes without changing the saved split.
  const min = split ? Math.max(0.1, 200 / size) : 0;
  const spare = preferred.reduce((sum, n) => sum + Math.max(0, n - min), 0);
  const saved = preferred.every((n) => n >= min)
    ? preferred
    : preferred.map(
        (n) => min + (Math.max(0, n - min) * (1 - count * min)) / spare,
      );
  const drag = useRef<{ x: number; widths: number[] } | null>(null);
  function save(next: number[]) {
    setSaved(next);
    try {
      window.sessionStorage.setItem(key(count), JSON.stringify(next));
    } catch {
      /* Use in memory. */
    }
  }
  function move(i: number, start: number[], delta: number) {
    const next = [...start];
    const change = Math.min(
      start[i + 1] - min,
      Math.max(min - start[i], delta),
    );
    next[i] += change;
    next[i + 1] -= change;
    return next;
  }
  function dragged(i: number, x: number) {
    const start = drag.current!;
    return move(i, start.widths, (x - start.x) / deck.current!.clientWidth);
  }
  return (
    <div
      ref={deck}
      className={
        count < 2
          ? "document-deck"
          : "document-deck multiple" + (split ? " split" : " compact")
      }
      style={
        count > 1
          ? {
              gridTemplateColumns: (split ? saved : equal(count))
                .map((n) => "minmax(0," + n + "fr)")
                .join(" "),
            }
          : undefined
      }
    >
      {children}
      {split &&
        saved.slice(1).map((_, i) => {
          const before = saved.slice(0, i).reduce((a, b) => a + b, 0);
          return (
            <div
              key={i}
              className="pane-divider"
              role="separator"
              aria-orientation="vertical"
              aria-label={"Resize documents " + (i + 1) + " and " + (i + 2)}
              tabIndex={0}
              aria-valuenow={Math.round(100 * (before + saved[i]))}
              aria-valuemin={Math.round(100 * (before + min))}
              aria-valuemax={Math.round(
                100 * (before + saved[i] + saved[i + 1] - min),
              )}
              title="Drag to resize. Double-click for equal widths."
              style={{ gridColumn: i + 1 }}
              onPointerDown={(e) => {
                if (e.button !== 0 || drag.current) return;
                e.currentTarget.setPointerCapture(e.pointerId);
                drag.current = { x: e.clientX, widths: saved };
              }}
              onPointerMove={(e) => {
                if (
                  drag.current &&
                  e.currentTarget.hasPointerCapture(e.pointerId)
                )
                  setSaved(dragged(i, e.clientX));
              }}
              onPointerUp={(e) => {
                if (
                  drag.current &&
                  e.currentTarget.hasPointerCapture(e.pointerId)
                )
                  save(dragged(i, e.clientX));
                drag.current = null;
              }}
              onLostPointerCapture={() => {
                if (drag.current) setSaved(drag.current.widths);
                drag.current = null;
              }}
              onDoubleClick={() => save(equal(count))}
              onKeyDown={(e) => {
                if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
                  e.preventDefault();
                  save(
                    move(
                      i,
                      saved,
                      ((e.key === "ArrowLeft" ? -1 : 1) * 24) /
                        deck.current!.clientWidth,
                    ),
                  );
                } else if (e.key === "Enter") save(equal(count));
              }}
            />
          );
        })}
    </div>
  );
}
