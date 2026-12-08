import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
} from "react";
import { createPortal, flushSync } from "react-dom";
import { WarningCircle, X } from "@phosphor-icons/react";
import { api, send } from "./api";
import { editorInputBelongsTo } from "./editor-input";
import { MarkdownEditor } from "./editor";
import { readHeadings } from "./read-headings";
import { resolveChapter, type ChapterTarget } from "./use-chapters";
import { InkPlayer } from "./ink-player";
import type { EditorHandle, LinkTarget, Selection } from "./editor-types";
import { FolderShare, type ShareAccess } from "./sharing";
import { LinkPicker } from "./link-picker";
import { LinkPreview } from "./link-preview";
import { FormattingTools } from "./formatting-tools";
import { publishPresence } from "./presence";
import { DraftRecoveryNotice } from "./draft-recovery";
import { useDocument } from "./use-document";
import {
  AppearancePanel,
  usePaneAppearance,
  documentFontFamily,
  useFontCategory,
} from "./appearance";
import { VersionHistory } from "./version-history";
import { IconButton } from "./ui";
import { documentFormat, documentName } from "./document-format";
import { CommentConversation, useConversation } from "./document-conversation";
import { DocumentFooter } from "./document-footer";
import { displayReport } from "./display-report";
import { DocumentFormatbar } from "./document-formatbar";
import { DocumentTopbar } from "./document-topbar";
import { uploadAttachment } from "./document-upload";
import {
  FileActionToast,
  Toast,
  useAction,
  useToast,
} from "./workspace-feedback";
import {
  DocumentOptions,
  DocumentSharePanel,
  OwnerLoginForm,
  WorkspaceSettings,
  downloadDocument,
  panelTitle,
} from "./workspace-panels";
import { baseName, within } from "./file-names";
import { TrashedDocument, TrashedNotice } from "./trash";
import { SharedDocumentNote } from "./workspace-sidebar";
import type { DocumentPort, Frame } from "./workspace-frame";
import {
  EmptyWorkspace,
  OpeningDocument,
  OwnerWelcome,
} from "./workspace-welcome";
import { type Entry, sharedToken } from "./model";
import type { Workspace } from "./workspace";

export function DocumentWorkspace({
  workspace,
  frame,
  id,
  column,
}: {
  id: string | null;
  column: number;
  workspace: Workspace;
  frame: Frame;
}) {
  const active = workspace.id === id;
  const multiple = workspace.tabs?.length > 1;
  const activate = () => {
    if (!active && id) workspace.activateTab(id);
  };
  const {
    config,
    entries,
    navigate,
    name,
    saveName,
    sidebar,
    setSidebar,
    loadTree,
    files,
  } = workspace;
  const {
    doc,
    setDoc,
    session,
    status,
    people,
    error: documentError,
    recovery,
    clearRecovery,
    storageWarning,
    setError,
    trashed,
    mediaRetry,
    reload,
    checkTrashed,
  } = useDocument(
    id,
    !!config && (config.owner || !!sharedToken),
    workspace.initialDocument?.id === id ? workspace.initialDocument : null,
  );
  // The tree follows renames made here, in other tabs and on the desktop, so
  // the open document takes its current path from there.
  const entry = useMemo(
    () =>
      id
        ? entries.find((item) => item.kind === "file" && item.id === id)
        : undefined,
    [entries, id],
  );
  // Visitors see names only; folder links list paths below the shared folder.
  const listed = entry
    ? (doc ? doc.owner : config?.owner)
      ? entry.path
      : baseName(entry.path)
    : null;
  const path = listed ?? doc?.path ?? trashed?.path ?? null;
  useEffect(() => {
    if (active && path) document.title = `${documentName(path)} · locdoc`;
  }, [active, path]);
  const reopenedFor = useRef<string | null>(null);
  useEffect(() => {
    if (!doc?.owner || !entry || entry.path === doc.path) return;
    if (documentFormat(entry.path) === documentFormat(doc.path)) {
      setDoc((value) =>
        value && value.id === entry.id ? { ...value, path: entry.path } : value,
      );
      return;
    }
    // A different format needs a different editor, so the document reopens,
    // once for each new name.
    if (reopenedFor.current === entry.path) return;
    reopenedFor.current = entry.path;
    void (session?.drafts.flush() ?? Promise.resolve()).then(reload, () =>
      setError(
        "Could not store unsaved changes. Keep this document open until connected.",
      ),
    );
  }, [entry?.path, doc?.path]);
  // Restoring brings the document back into the tree; open it again then.
  const trashedTree = useRef<typeof entries | null>(null);
  useEffect(() => {
    if (!trashed) {
      trashedTree.current = null;
      return;
    }
    if (!trashedTree.current) trashedTree.current = entries;
    else if (entries !== trashedTree.current && entry) reload();
  }, [trashed, entries, entry]);
  // Deleting the open document, or a folder holding it, from this sidebar.
  const trashEvent = files.trashed;
  const handledTrash = useRef(trashEvent?.seq ?? 0);
  useEffect(() => {
    if (!trashEvent || trashEvent.seq === handledTrash.current) return;
    handledTrash.current = trashEvent.seq;
    if (doc && within(doc.path, trashEvent.item.path)) checkTrashed();
  }, [trashEvent?.seq]);
  const format = documentFormat(doc?.path);
  const appearance = usePaneAppearance(workspace.appearance).forFormat(format);
  const {
    font,
    fontSize,
    setFontSize,
    lineHeight,
    pageWidth,
    scrollPastEnd,
    paragraphSpacing,
  } = appearance;
  const fontCategory = useFontCategory(font);
  const [shareFolderPath, setShareFolderPath] = useState<string | null>(null);
  const [panel, setPanel] = useState<string | null>(null);
  const [playingInk, setPlayingInk] = useState(false);
  const { toast, tell, dismiss } = useToast();
  const { busy, action } = useAction(tell);
  const error = documentError || workspace.error;
  const [apiKey, setApiKey] = useState("");
  const editor = useRef<EditorHandle>(null);
  const { setChapterSource } = frame;
  useLayoutEffect(() => {
    if (!active) return;
    if (session)
      setChapterSource({
        id: session.id,
        text: session.ydoc.getText("content"),
      });
    else if (id && documentError) setChapterSource({ id, text: null });
    else return;
    return () => setChapterSource(null);
  }, [active, session, id, !!documentError, setChapterSource]);
  const requested = active ? workspace.chapter : null;
  const shownChapter = useRef<typeof requested>(null);
  useLayoutEffect(() => {
    if (
      !requested ||
      requested === shownChapter.current ||
      requested.id !== session?.id ||
      !editor.current
    )
      return;
    const text = session.ydoc.getText("content");
    const request = new window.AbortController();
    const { signal } = request;
    const cancel = (event?: Event) => {
      if (
        event &&
        surface.current &&
        !editorInputBelongsTo(surface.current, event)
      )
        return;
      shownChapter.current = requested;
      request.abort();
    };
    for (const event of ["wheel", "touchstart", "pointerdown", "keydown"])
      window.addEventListener(event, cancel, {
        capture: true,
        passive: true,
        signal,
      });
    const jump = async () => {
      // Allow one concurrent edit during parsing without chasing a moving target indefinitely.
      for (let attempt = 0; attempt < 2; attempt++) {
        const source = text.toString();
        const list = await readHeadings(source, format, signal);
        if (signal.aborted) return;
        if (text.toString() !== source) continue;
        const pos = resolveChapter(list, requested.target);
        if (pos === undefined)
          tell("That heading has changed. Choose it again in Folders.");
        else editor.current?.jump(pos);
        return cancel();
      }
      tell("That heading has changed. Choose it again in Folders.");
      cancel();
    };
    void jump().catch(() => {
      if (signal.aborted) return;
      tell("Could not open this heading.");
      cancel();
    });
    return () => request.abort();
  }, [requested, session, format, tell]);
  // Appearance changes happen outside CodeMirror's DOM. Measure after the
  // updated CSS applies, keeping selection and caret geometry in sync.
  useLayoutEffect(() => {
    editor.current?.measure();
  }, [
    font,
    fontCategory,
    fontSize,
    lineHeight,
    pageWidth,
    paragraphSpacing,
    scrollPastEnd,
    playingInk,
  ]);
  const [linkSelection, setLinkSelection] = useState<Selection | null>(null);
  const [linkTarget, setLinkTarget] = useState<LinkTarget | null>(null);
  const closeLink = useCallback(() => setLinkTarget(null), []);
  const startLink = () => {
    if (!doc?.edit || documentFormat(doc.path) !== "markdown") return;
    setLinkSelection(editor.current?.selection() || null);
    setLinkTarget(null);
    setPanel("link");
  };
  const fileInput = useRef<HTMLInputElement>(null);
  const dialog = useRef<HTMLDialogElement>(null);
  const appearanceTrigger = useRef<HTMLButtonElement>(null);
  const sidebarTrigger = useRef<HTMLButtonElement>(null);
  const surface = useRef<HTMLElement>(null);
  const capturedDisplay = useRef("");
  const closeHistory = () => {
    setPanel(null);
    requestAnimationFrame(() => {
      if (surface.current?.dataset.active !== "true") return;
      editor.current?.measure();
      surface.current
        ?.querySelector<HTMLButtonElement>('[aria-label="Document options"]')
        ?.focus({ preventScroll: true });
    });
  };
  const accessQuery = sharedToken
    ? `?token=${encodeURIComponent(sharedToken)}`
    : "";
  const endpoint = useCallback(
    (suffix = "") => `/api/docs/${id}${suffix}${accessQuery}`,
    [id, accessQuery],
  );
  const thread = useConversation({
    surface,
    editor,
    endpoint,
    ready: !!doc,
    source: session?.ydoc.getText("content"),
    plain: format === "text" || format === "ink",
    name,
    action,
  });
  const { comments, conversation, selection, currentComment } = thread;
  useEffect(() => {
    if (session) publishPresence(session.provider.awareness, name);
  }, [name, session]);
  useEffect(() => {
    if (!active) return;
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key === "s") {
        e.preventDefault();
        tell("Changes save automatically.");
      }
      if (e.key === "Escape") {
        setLinkTarget(null);
        if (!dialog.current?.open) thread.close();
        setPanel(null);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [active, tell]);
  // Hook order: this runs after useConversation's reveal effect. Closing a
  // modal dialog refocuses what had focus when it opened, so an update that
  // closed a dialog and opened a conversation would take focus from the
  // composer. No dialog control opens a conversation.
  useEffect(() => {
    if (active && panel && panel !== "appearance" && panel !== "history")
      dialog.current?.showModal();
    else dialog.current?.close();
  }, [panel, active]);
  const openDocument = async (next: string | null, target?: ChapterTarget) => {
    try {
      const moved = await navigate(id, next, prepareNavigation, target);
      if (moved && window.innerWidth <= 760) setSidebar(false);
      return moved;
    } catch {
      setError(
        "Could not store unsaved changes. Keep this document open until connected.",
      );
      return false;
    }
  };
  const choose = (entry: Entry, target?: ChapterTarget) => {
    void openDocument(entry.id, target);
  };
  const upload = (file: File) =>
    action(() =>
      uploadAttachment(file, {
        doc,
        session,
        editor,
        accessQuery,
        setDoc,
        tell,
      }),
    );
  const openCreate = (kind: "file" | "folder") => files.startCreate(kind);
  const prepareNavigation = async () => {
    if (!session) return;
    // A keystroke during an IndexedDB write starts another draft revision.
    const { drafts } = session;
    do {
      await drafts.flush();
    } while (drafts.pending && !drafts.stored);
  };
  // A document created from the sidebar opens ready for writing.
  useEffect(() => {
    if (
      workspace.id !== id ||
      !session ||
      !doc ||
      !files.takeEditorFocus(doc.id)
    )
      return;
    const active = document.activeElement;
    if (active && active !== document.body && !active.closest(".sidebar"))
      return;
    requestAnimationFrame(() => {
      if (surface.current?.dataset.active === "true") editor.current?.focus();
    });
  }, [session]);
  const shareFolder = (path: string) => {
    setShareFolderPath(path);
    setPanel("folder-share");
  };
  // The sidebar stays mounted as documents open; while this document is
  // open, it acts through this render's handlers, and gives keyboard focus
  // back to this document's Open sidebar.
  const port: DocumentPort = {
    choose,
    open: openDocument,
    prepare: prepareNavigation,
    shareFolder,
    settings: () => {
      capturedDisplay.current = config?.owner ? displayReport(document) : "";
      setPanel("settings");
    },
    trigger: sidebarTrigger,
    focusesEditor: () => !!id && files.focusesEditor(id),
  };
  const ports = frame.port;
  const own = useRef<DocumentPort | null>(null);
  useLayoutEffect(() => {
    if (active) own.current = ports.current = port;
  });
  useLayoutEffect(
    () => () => {
      if (ports.current === own.current) ports.current = null;
    },
    [ports, active],
  );
  useLayoutEffect(() => {
    if (!active) {
      setPanel(null);
      setLinkTarget(null);
    }
  }, [active]);
  const closeTab = async () => {
    if (!id) return;
    try {
      await workspace.closeTab(id, prepareNavigation);
    } catch {
      setError(
        "Could not store unsaved changes. Keep this document open until connected.",
      );
    }
  };
  const updateShare = async (permission: string, rotate = false) => {
    const result = await api<ShareAccess>(
      endpoint("/share"),
      send("POST", { permission, rotate }),
    );
    setDoc((d) => (d ? { ...d, ...result } : d));
    await loadTree();
  };
  const login = () =>
    action(async () => {
      await api("/api/login", send("POST", { key: apiKey }));
      setApiKey("");
      location.reload();
    });
  const toggleAppearance = () =>
    setPanel((current) => (current === "appearance" ? null : "appearance"));
  const filename = path ? documentName(path) : "Your workspace";
  const duplicateName = useMemo(
    () =>
      multiple &&
      entries.some(
        (item) =>
          item.kind === "file" &&
          item.id !== null &&
          item.id !== id &&
          workspace.tabs.includes(item.id) &&
          documentName(item.path) === filename,
      ),
    [multiple, entries, id, workspace.tabs, filename],
  );
  const tabName = !path
    ? error
      ? "Unavailable"
      : "Opening…"
    : duplicateName
      ? (entry?.path ?? path)
      : filename;
  // Only Markdown can hold links, images and videos.
  const markdown = format === "markdown";
  const formattingTools = (expanded = false) =>
    doc && (
      <FormattingTools
        expanded={expanded}
        format={format}
        editable={doc.edit}
        busy={busy}
        onEdit={(command) => {
          setPanel(null);
          if (editor.current) command(editor.current);
        }}
        onLink={startLink}
        onUpload={() => {
          setPanel(null);
          fileInput.current?.click();
        }}
        onComment={() => {
          setPanel(null);
          thread.start();
        }}
      />
    );
  // The document's appearance applies to its own part of the workspace.
  const style = {
    "--doc-font": documentFontFamily(font, fontCategory),
    "--doc-size": `${fontSize}px`,
    "--doc-line-height": lineHeight,
    "--doc-width": pageWidth === null ? undefined : `${pageWidth}px`,
    "--doc-end-space": scrollPastEnd ? "50cqh" : "0px",
    "--doc-paragraph-spacing": paragraphSpacing,
  } as CSSProperties;

  return (
    <>
      {active &&
        sharedToken &&
        doc &&
        !config?.folder &&
        frame.note &&
        createPortal(
          <SharedDocumentNote doc={doc} filename={filename} />,
          frame.note,
        )}
      {/* While the drawer covers the document, the document is out of reach. */}
      <main
        ref={surface}
        className="workspace"
        style={{ ...style, "--pane-column": column } as CSSProperties}
        data-active={active}
        aria-label={multiple ? (path ?? "Opening document") : undefined}
        inert={frame.covered || panel === "history"}
        aria-hidden={panel === "history" || undefined}
      >
        {active && (
          <div className="document-controls">
            <DocumentTopbar
              doc={doc}
              path={path}
              filename={filename}
              modified={entry?.modified}
              people={people}
              sidebar={sidebar}
              openSidebar={() => setSidebar(true)}
              sidebarTrigger={sidebarTrigger}
              commentsOpen={thread.commentsOpen}
              toggleComments={thread.toggle}
              share={trashed ? undefined : () => setPanel("share")}
              openWorkspace={
                sharedToken && config && !config.owner
                  ? () => setPanel("login")
                  : undefined
              }
            />
            {doc && (
              <DocumentFormatbar
                editable={doc.edit}
                format={format}
                font={font}
                fontSize={fontSize}
                setFontSize={setFontSize}
                appearanceOpen={panel === "appearance"}
                toggleAppearance={toggleAppearance}
                appearanceTrigger={appearanceTrigger}
                optionsOpen={panel === "document"}
                openOptions={() => setPanel("document")}
                formatFountain={(kind) => editor.current?.formatFountain(kind)}
                tools={formattingTools()}
                playingInk={playingInk}
                toggleInk={() => setPlayingInk((value) => !value)}
              />
            )}
          </div>
        )}
        {multiple && (
          <div className="document-tab">
            <button
              type="button"
              className="document-tab-name"
              title={path ?? undefined}
              aria-pressed={active}
              onClick={() => {
                flushSync(activate);
                editor.current?.focus();
              }}
            >
              <bdi>{tabName}</bdi>
            </button>
            <button
              type="button"
              className="document-tab-close"
              aria-label={`Close tab ${tabName}`}
              title="Close tab"
              onClick={() => void closeTab()}
            >
              <X size={15} />
            </button>
          </div>
        )}
        <div
          className="document-body"
          onPointerDownCapture={activate}
          onFocusCapture={activate}
          onClickCapture={activate}
        >
          {storageWarning && (
            <div className="storage-notice" role="status">
              {storageWarning}
            </div>
          )}
          {trashed && doc && (
            <TrashedNotice files={files} item={trashed.item} />
          )}
          <DraftRecoveryNotice
            records={recovery}
            dismiss={clearRecovery}
            onError={setError}
          />
          {error && (
            <div className="error-banner" role="alert">
              <WarningCircle />
              <span>{error}</span>
              <button onClick={() => location.reload()}>Reload</button>
            </div>
          )}
          <div
            className={`document-layout ${panel === "appearance" ? "with-appearance" : ""} ${format === "ink" && playingInk ? "with-ink-player" : ""}`}
          >
            {panel === "appearance" && (
              <AppearancePanel
                owner={!!config?.owner}
                value={appearance}
                onClose={() => {
                  setPanel(null);
                  appearanceTrigger.current?.focus({ preventScroll: true });
                }}
              />
            )}
            {trashed && !doc ? (
              <TrashedDocument
                files={files}
                item={trashed.item}
                path={trashed.path}
              />
            ) : !config ? (
              <OpeningDocument />
            ) : !config.owner && !sharedToken ? (
              <OwnerWelcome onOpen={() => setPanel("login")} />
            ) : !doc &&
              !error &&
              Boolean((sharedToken && !config.folder) || id) ? (
              <OpeningDocument />
            ) : !doc ? (
              <EmptyWorkspace
                config={config}
                error={error}
                onCreate={() => openCreate("file")}
              />
            ) : (
              <div className="writing-pane">
                <div
                  className="document-canvas"
                  onClick={(event) => {
                    // Native editor selections and media controls own their clicks.
                    if (event.target === event.currentTarget)
                      editor.current?.focus();
                  }}
                >
                  {session ? (
                    <div>
                      <MarkdownEditor
                        key={session.ydoc.clientID}
                        ref={editor}
                        {...session}
                        editable={doc.edit}
                        id={doc.id}
                        scrollKey={`locdoc.scroll.${config.owner ? "owner" : config.guest}.${doc.id}`}
                        token={doc.mediaToken || sharedToken}
                        owner={doc.owner}
                        mediaRetry={mediaRetry}
                        path={doc.path}
                        entries={entries}
                        onLink={setLinkTarget}
                        onInsertLink={markdown ? startLink : undefined}
                        onIntegrityError={setError}
                        onComment={thread.start}
                        onUpload={
                          markdown
                            ? upload
                            : () =>
                                tell(
                                  "Use a Markdown document for images and videos.",
                                )
                        }
                        comments={comments}
                        activeComment={currentComment?.id}
                        commentDraft={selection}
                        onOpenComment={thread.open}
                        conversation={
                          conversation && (
                            <CommentConversation
                              thread={thread}
                              busy={busy}
                              editable={!!doc?.edit}
                            />
                          )
                        }
                      />
                    </div>
                  ) : (
                    <div className="loading-surface">
                      <div className="loading-line" />
                      <div className="loading-line" />
                    </div>
                  )}
                </div>
              </div>
            )}
            {doc && session && format === "ink" && playingInk && (
              <InkPlayer
                key={doc.id}
                text={session.ydoc.getText("content")}
                path={entry?.path || doc.path}
                entries={entries}
                accessQuery={accessQuery}
                onClose={() => {
                  setPlayingInk(false);
                  surface.current
                    ?.querySelector<HTMLButtonElement>(".ink-play-button")
                    ?.focus();
                }}
              />
            )}
          </div>
          <DocumentFooter
            status={status}
            doc={doc}
            id={id}
            text={session?.ydoc.getText("content")}
          />
        </div>
        <input
          ref={fileInput}
          className="visually-hidden"
          type="file"
          accept="image/png,image/jpeg,image/gif,image/webp,image/avif,video/mp4,video/webm,video/quicktime"
          onChange={(e) => {
            const f = e.target.files?.[0];
            if (f) upload(f);
            e.target.value = "";
          }}
        />
        {active && (
          <dialog
            ref={dialog}
            aria-labelledby="panel-title"
            className="dialog"
            onCancel={() => setPanel(null)}
            onClick={(e) => {
              if (e.target === dialog.current) setPanel(null);
            }}
          >
            <div className="dialog-content">
              <div className="dialog-heading">
                <h2 id="panel-title">{panelTitle(panel)}</h2>
                <IconButton label="Close dialog" onClick={() => setPanel(null)}>
                  <X size={18} />
                </IconButton>
              </div>
              {panel === "link" && doc?.edit && (
                <LinkPicker
                  entries={entries}
                  selection={linkSelection?.quote || ""}
                  onInsert={(url, label) => {
                    const cell = editor.current?.insertLink(
                      url,
                      label,
                      linkSelection?.anchor || null,
                    );
                    setPanel(null);
                    requestAnimationFrame(() => {
                      if (cell?.isConnected) cell.focus();
                      else editor.current?.focus();
                    });
                  }}
                />
              )}
              {panel === "share" && doc && !trashed && (
                <DocumentSharePanel
                  doc={doc}
                  path={path ?? doc.path}
                  filename={filename}
                  name={name}
                  onChange={updateShare}
                />
              )}
              {panel === "folder-share" && config?.owner && shareFolderPath && (
                <FolderShare
                  key={shareFolderPath}
                  path={shareFolderPath}
                  name={name}
                  onChanged={loadTree}
                />
              )}
              {panel === "login" && (
                <OwnerLoginForm
                  apiKey={apiKey}
                  setApiKey={setApiKey}
                  busy={busy}
                  onSubmit={login}
                />
              )}
              {panel === "settings" && (
                <WorkspaceSettings
                  displayReport={capturedDisplay.current}
                  config={config}
                  id={id}
                  doc={doc}
                  session={session}
                  endpoint={endpoint}
                  name={name}
                  saveName={saveName}
                  files={files}
                  toggleAppearance={toggleAppearance}
                  lock={() =>
                    action(async () => {
                      await api("/api/logout", send("POST"));
                      location.href = "/";
                    })
                  }
                />
              )}
              {panel === "document" && doc && (
                <DocumentOptions
                  doc={doc}
                  format={format}
                  endpoint={endpoint()}
                  formatting={formattingTools(true)}
                  onDownload={() => {
                    downloadDocument(doc, session);
                    setPanel(null);
                  }}
                  onHistory={() => setPanel("history")}
                  onRename={(path) => {
                    setDoc((doc) => (doc ? { ...doc, path } : doc));
                    files.renamed(doc.id, path);
                    setPanel(null);
                  }}
                />
              )}
            </div>
          </dialog>
        )}
      </main>
      {active && panel === "history" && doc && (
        <VersionHistory
          endpoint={endpoint}
          path={doc.path}
          documentId={doc.id}
          token={doc.mediaToken || sharedToken}
          covered={frame.covered}
          style={style}
          onClose={closeHistory}
          onRestore={() => {
            closeHistory();
            tell("Version restored. Your previous text was kept in history.");
          }}
        />
      )}
      {active && linkTarget && doc && (
        <LinkPreview
          key={linkTarget.url}
          target={linkTarget}
          source={doc.id}
          token={sharedToken}
          onClose={closeLink}
          tabActions={!sharedToken && workspace.tabs ? workspace : undefined}
          onDocument={(next) => {
            if (sharedToken && !config?.folder) {
              void session?.drafts
                .flush()
                .then(() => location.assign(`/d/${next}`))
                .catch(() =>
                  setError(
                    "Could not store unsaved changes. Keep this document open until connected.",
                  ),
                );
            } else void openDocument(next);
          }}
        />
      )}
      {active && (
        <>
          <div className="toast-region">
            <Toast message={toast} onDismiss={dismiss} />
            <FileActionToast files={files} />
          </div>
          <div
            className="visually-hidden"
            aria-live="polite"
            aria-atomic="true"
          >
            <span key={files.announcement.seq}>{files.announcement.text}</span>
          </div>
        </>
      )}
    </>
  );
}
