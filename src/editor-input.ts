// A pointer can reach a pane before React marks it active. Use the original
// event path even if a click removes its own button. Switching or resizing
// panes leaves open conversations and pending reading positions alone.
export function editorInputBelongsTo(host: Element, event: Event) {
  const workspace = host.closest("main.workspace");
  if (!workspace) return true;
  for (const node of event.composedPath()) {
    if (!(node instanceof window.Element)) continue;
    if (node.matches(".document-tab, .pane-divider")) return false;
    if (node.matches("main.workspace")) return node === workspace;
  }
  // Shared controls such as the sidebar belong to the active pane.
  return workspace.getAttribute("data-active") !== "false";
}
