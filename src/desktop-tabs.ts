import { useSyncExternalStore } from "react";

const desktop = "(min-width: 900px) and (hover: hover) and (pointer: fine)";
function subscribe(change: () => void) {
  const media = window.matchMedia?.(desktop);
  media?.addEventListener?.("change", change);
  return () => media?.removeEventListener?.("change", change);
}
export function useDesktopTabs() {
  return useSyncExternalStore(
    subscribe,
    () => !!window.matchMedia?.(desktop)?.matches,
    () => false,
  );
}
