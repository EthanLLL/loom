import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react"
import { buildTimeline, foldTools, isBusy, type Transcript } from "./agent"
import type { AgentInfo, OutputFile } from "./api"
import { itemForPath, type CanvasItem } from "./canvasItems"
import { ChatContext, type ChatScope } from "./chat/context"
import { OutputLink as OutputLinkButton } from "./chat/Files"
import { QueuePanel } from "./chat/QueuePanel"
import { Timeline } from "./chat/Timeline"
import { OutputLink } from "./outputLink"
import { native } from "./native"
import { useVisible } from "./push"
import { useAgent } from "./useAgent"
import { useAttachments, useFileDrop, type Attachments } from "./useAttachments"

/** What the bar and the box to write in are drawn from. */
export type ChatParts = {
  session: AgentInfo
  transcript: Transcript
  busy: boolean
  attachments: Attachments
  send: (text: string) => void
  interrupt: () => void
  rename: (title: string) => void
}

type Props = {
  session: AgentInfo
  onOpenCanvas: (item: CanvasItem) => void
  onRevealFolder: (path: string) => void
  // A message to show, as a search hit names it: scrolled to and marked.
  // `at` makes the same hit picked twice a second jump.
  focus?: { seq: number; at: number } | null
  // Whether the conversation is in front of the user, the page being
  // visible aside: not under a maximized column, a drawer or the app's list.
  looking?: boolean
  // A turn left outputs (their top-level paths), or a message brought
  // attachments (no paths).
  onFilesChanged: (outputs: string[]) => void
  // The bar and the box are the caller's: the browser's own (chat/Header,
  // chat/Composer), or the iOS app's composer and no bar, the app drawing
  // its own. So each bundle carries only the ones it shows.
  header?: (parts: ChatParts) => ReactNode
  composer: (parts: ChatParts) => ReactNode
}

/**
 * One conversation: its bar, the transcript, anything queued, and the box to
 * write in. The parts live in `chat/`; this holds the session's state — the
 * transcript from its channel and the attachments on their way — and hands
 * each part what it needs.
 */
export function Chat({
  session,
  onOpenCanvas,
  onRevealFolder,
  focus,
  looking = true,
  onFilesChanged,
  header,
  composer,
}: Props) {
  // The app passes a fresh function each render; reaching it through a ref
  // keeps what the transcript sees stable, so its memoised entries stay put.
  const openRef = useRef(onOpenCanvas)
  openRef.current = onOpenCanvas
  const openCanvas = useCallback((item: CanvasItem) => openRef.current(item), [])
  const revealRef = useRef(onRevealFolder)
  revealRef.current = onRevealFolder
  const revealFolder = useCallback((path: string) => revealRef.current(path), [])

  const { transcript, joinError, submit, interrupt, dropQueued, rename, seen, loadEarlier, fillGap, reach } = useAgent(
    session.id,
    (event) => {
      if (event.kind === "output_files") {
        const files = (event.payload.files as OutputFile[] | undefined) ?? []
        onFilesChanged(files.map((f) => f.path))
      } else if (event.kind === "user") onFilesChanged([])
      // A turn that just built a page opens it — only then, and only for the
      // page. Anything else waits for a click.
      const open = event.kind === "output_files" ? event.payload.open : null
      if (typeof open === "string") {
        const item = itemForPath(open)
        if (item) openCanvas(item)
      }
    },
  )
  // Once joined, the message asked for is fetched if it is not held, then
  // handed to the timeline to scroll to.
  const [target, setTarget] = useState<{ key: string; at: number } | null>(null)
  const joined = transcript.lastSeq > 0
  const reachedRef = useRef<number | null>(null)
  useEffect(() => {
    if (!focus || !joined || reachedRef.current === focus.at) return
    reachedRef.current = focus.at
    reach(focus.seq).then(
      (ok) => ok && setTarget({ key: `e${focus.seq}`, at: focus.at }),
      () => {},
    )
  }, [focus, joined, reach])

  const busy = isBusy(transcript)

  // Read once a turn has ended in front of the user, or when they come back
  // to one that ended while they were away. Mid-turn there is nothing to
  // read yet, so a streaming reply sends nothing.
  const visible = useVisible()
  const lastSeq = transcript.lastSeq
  useEffect(() => {
    if (visible && looking && !busy && lastSeq > 0) seen(lastSeq)
  }, [visible, looking, busy, lastSeq, seen])
  // Kept while the transcript is: the timeline follows the end whenever the
  // items change, so a fresh array on every render (the app's keys re-render
  // it) would pull it back down just after `gg` or `k` scrolled it up.
  const items = useMemo(() => foldTools(buildTimeline(transcript), busy), [transcript, busy])

  const scope = useMemo<ChatScope>(
    () => ({ sessionId: session.id, openCanvas, revealFolder, answer: submit }),
    [session.id, openCanvas, revealFolder, submit],
  )
  // `output/…` links in a reply open in the canvas or download; see markdown.tsx.
  const renderOutput = useCallback(
    (path: string, label: ReactNode) => <OutputLinkButton path={path} label={label} />,
    [],
  )

  const attachments = useAttachments(session.id)
  // Dropping is accepted anywhere in the conversation, not just on the
  // composer: by the time you have dragged a screenshot this far, aiming at a
  // 40-pixel target is the last thing you want to do. In the iOS app the
  // native composer takes drops instead.
  const drop = useFileDrop(attachments.add)
  const dropping = native ? { dragging: false, handlers: {} } : drop

  const send = (text: string) => {
    submit(text, attachments.ready)
    attachments.clear()
  }
  const parts: ChatParts = { session, transcript, busy, attachments, send, interrupt, rename }

  return (
    <ChatContext.Provider value={scope}>
      <div
        className={
          "chat @container flex min-h-0 min-w-0 flex-1 flex-col bg-background font-sans text-foreground" +
          (dropping.dragging ? " outline-1 -outline-offset-2 outline-primary outline-dashed" : "")
        }
        {...dropping.handlers}
      >
        {/* A band at the top rather than an overlay: an overlay over the
            transcript would hide what you are attaching the file to. */}
        {dropping.dragging && (
          <div className="shrink-0 bg-primary px-4 py-1 text-center text-sm text-primary-foreground">
            Drop to attach to this conversation
          </div>
        )}

        {header?.(parts)}

        {joinError && (
          <div className="shrink-0 bg-destructive/10 px-4 py-1.5 text-sm text-destructive">{joinError}</div>
        )}

        <OutputLink.Provider value={renderOutput}>
          <Timeline
            items={items}
            earlier={transcript.truncatedBefore !== null}
            loadEarlier={loadEarlier}
            fillGap={fillGap}
            target={target}
          />
        </OutputLink.Provider>

        {transcript.queue.length > 0 && (
          <QueuePanel
            messages={transcript.queue}
            interrupted={transcript.status === "interrupted"}
            onDrop={dropQueued}
          />
        )}

        {composer(parts)}
      </div>
    </ChatContext.Provider>
  )
}
