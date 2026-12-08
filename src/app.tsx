import { DocumentWorkspace } from "./document-workspace";
import { useWorkspace, type Workspace } from "./workspace";
import { McpAuthorization } from "./mcp-authorization";
import { DocumentDeck } from "./document-deck";
import { WorkspaceFrame } from "./workspace-frame";

export function WorkspaceView({ workspace }: { workspace: Workspace }) {
  // Keep each document mounted when focus moves between panes.
  const ids = workspace.tabs?.length ? workspace.tabs : [workspace.id];
  return (
    <WorkspaceFrame workspace={workspace}>
      {(frame) => (
        <DocumentDeck count={ids.length}>
          {ids.map((id, index) => (
            <DocumentWorkspace
              key={id || "empty"}
              workspace={workspace}
              frame={frame}
              id={id}
              column={index + 1}
            />
          ))}
        </DocumentDeck>
      )}
    </WorkspaceFrame>
  );
}
function WorkspaceApp() {
  return <WorkspaceView workspace={useWorkspace()} />;
}
export function App() {
  const request = new URLSearchParams(location.search).get("mcp_authorize");
  return request ? <McpAuthorization request={request} /> : <WorkspaceApp />;
}
