import { ArrowLeft01Icon, Cancel01Icon, Download04Icon, Maximize01Icon, Minimize01Icon, ReloadIcon } from "@hugeicons/core-free-icons"
import { useEffect, useMemo, useRef, useState, type ReactNode } from "react"
import {
  canvasBase,
  downloadAgentOutput,
  downloadAgentZip,
  downloadAttachment,
  type AgentInfo,
  type CanvasBases,
} from "./api"
import { viewerFor, type CanvasItem, type Viewer } from "./canvasItems"
import { Gallery, type GalleryRoute } from "./Gallery"
import { Markdown } from "./markdown"
import { useNativeAction, usePost } from "./native"
import { PaneButton, PaneHead, PaneNote, PaneTitle } from "./Pane"

/**
 * The canvas: one session's output, shown beside the chat. Pages and PDFs go
 * in a sandboxed iframe and render as the browser renders them. Everything
 * else gets a viewer of loom's own, because a bare file in an iframe is shown
 * the way it would be in a tab of its own, and not well: an image at its full
 * size with no fit (Chrome only shrinks one to fit in a top-level tab), text
 * black on white beside a dark app, markdown as its source.
 *
 * The viewers read the file from the same signed URL the iframe would, so
 * nothing about who can see what changes. Markdown goes through the chat's own
 * renderer, which never puts model text into the DOM as markup.
 *
 * `sandbox` without `allow-same-origin` puts the page on an opaque origin, so
 * nothing it runs can reach loom's token or API — and the server sends the
 * same sandbox as a CSP header in case the URL is ever opened on its own. A
 * PDF is the exception, on both sides: Chrome refuses to show one sandboxed.
 *
 * With nothing to show, or when its head's grid button is pressed, it shows
 * the files instead, as Photos does (Gallery.tsx): every session's album, so
 * a file of any session opens here without opening its conversation. It
 * starts at this session's album; a folder card in the chat opens it on that
 * folder (`reveal`). The iOS app has its own (`tree` false; ios/Pane.tsx).
 */
export function Canvas({
  sessionId,
  item,
  filesRev,
  onOpen,
  narrow,
  onBack,
  maximized,
  onToggleMaximized,
  sessions = [],
  reveal = null,
  onMoved,
  tree = true,
  owner,
  onClose,
}: {
  sessionId: string | null
  item: CanvasItem | null
  // Moves when the session's files may have changed; see `Gallery`.
  filesRev: number
  onOpen: (item: CanvasItem) => void
  narrow: boolean
  onBack: () => void
  maximized: boolean
  onToggleMaximized: () => void
  // Every session, for the albums.
  sessions?: AgentInfo[]
  // An output folder to open the files on, and when it was asked.
  reveal?: { path: string; at: number } | null
  // A file renamed or deleted in the files, of whichever session.
  onMoved?: (session: string, source: "output" | "files", from: string, to: string | null) => void
  // Whose canvas it is, with several on the desk; and closing it, there.
  owner?: string
  onClose?: () => void
  tree?: boolean
}) {
  // With whose session it is: another's file waits for its own.
  const [signed, setBase] = useState<(CanvasBases & { session: string }) | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [reloads, setReloads] = useState(0)
  const [downloading, setDownloading] = useState(false)
  // Whose file is shown: this session's, or one opened from another's album.
  const owning = item?.session ?? sessionId
  // The files, over what is shown, when asked for; with nothing shown, at
  // this session's album.
  const [browsing, setBrowsing] = useState<GalleryRoute | null>(null)
  const route: GalleryRoute | null = !tree
    ? null
    : (browsing ?? (item ? null : sessionId ? { level: "album", session: sessionId } : { level: "albums" }))
  // Where the files were left, to go back to from what was opened there.
  const [left, setLeft] = useState<GalleryRoute | null>(null)

  // Something opened: shown. From outside (a card in the chat, a turn's
  // page), its way back is its session's album, not where the files were.
  const picking = useRef(false)
  useEffect(() => {
    setBrowsing(null)
    if (!picking.current) setLeft(null)
    picking.current = false
  }, [item?.path, item?.session, item?.rev])
  useEffect(() => {
    if (reveal && sessionId) {
      setBrowsing({ level: "folder", session: sessionId, name: reveal.path.split("/")[0] })
    }
  }, [reveal, sessionId])

  const pick = (picked: CanvasItem) => {
    setLeft(route)
    picking.current = true
    // This session's own, as a card in its chat would name it.
    onOpen(picked.session === sessionId ? { ...picked, session: undefined } : picked)
    setBrowsing(null)
  }
  // What the way back from the item shown goes to.
  const back: GalleryRoute = left ?? (owning ? { level: "album", session: owning } : { level: "albums" })
  const up = (r: GalleryRoute): GalleryRoute =>
    r.level === "folder" ? { level: "album", session: r.session } : { level: "albums" }
  const titleOf = (r: GalleryRoute) =>
    r.level === "albums"
      ? "Canvas"
      : r.level === "folder"
        ? r.name
        : (sessions.find((s) => s.id === r.session)?.title ?? r.session)

  useEffect(() => {
    if (!owning) return
    let live = true
    setBase(null)
    canvasBase(owning).then(
      (b) => live && setBase({ ...b, session: owning }),
      (e: Error) => live && setError(e.message),
    )
    return () => {
      live = false
    }
  }, [owning])

  const base = signed?.session === owning ? signed : null
  const src =
    base && item
      ? (item.source === "files" ? base.files : base.output) +
        item.path.split("/").map(encodeURIComponent).join("/")
      : null

  const download = () => {
    if (!owning || !item || downloading) return
    setDownloading(true)
    const { kind, path } = item.download
    ;(kind === "dir"
      ? downloadAgentZip(owning, path)
      : kind === "attachment"
        ? downloadAttachment(owning, path)
        : downloadAgentOutput(owning, path))
      .catch((e: Error) => setError(e.message))
      .finally(() => setDownloading(false))
  }

  // The iOS app draws this head as glass over its pane web view (ios/Pane.tsx):
  // what it shows comes from here, and its buttons come back as actions.
  useNativeAction("canvas-reload", () => setReloads((n) => n + 1))
  useNativeAction("canvas-download", download)
  // No title while empty: the app has its own word for the canvas.
  usePost({ pane: { kind: "canvas", title: item ? item.title : "", item: item !== null } })

  return (
    <div className="flex min-h-0 flex-1 flex-col">
      <PaneHead
        main
        title={
          <>
            {/* One way back, as a stack: from what is shown to the grid it
                was opened from (a card in the chat: its session's album),
                from a folder to its album, from an album to all of them; on
                a phone, from there (or with no files) to the chat. */}
            {narrow && (!tree || route?.level === "albums") && (
              <PaneButton icon={ArrowLeft01Icon} onClick={onBack} title="Back to the chat" />
            )}
            {route && route.level !== "albums" && (
              <PaneButton icon={ArrowLeft01Icon} onClick={() => setBrowsing(up(route))} title={`Back to ${titleOf(up(route))}`} />
            )}
            {!route && item && tree && (
              <PaneButton
                icon={ArrowLeft01Icon}
                onClick={() => setBrowsing(back)}
                title={`Back to ${titleOf(back)}`}
              />
            )}
            <PaneTitle hint={route ? undefined : item?.path}>
              {route ? titleOf(route) : item ? item.title : "Canvas"}
              {owner && <span className="font-normal text-muted-foreground"> · {owner}</span>}
            </PaneTitle>
          </>
        }
      >
        {item && !route && (
          <>
            {!narrow && (
              <PaneButton
                icon={maximized ? Minimize01Icon : Maximize01Icon}
                onClick={onToggleMaximized}
                title={maximized ? "Back among the other windows (Esc)" : "Fill the desk"}
              />
            )}
            <PaneButton icon={ReloadIcon} onClick={() => setReloads((n) => n + 1)} title="Reload" />
            <PaneButton
              icon={Download04Icon}
              onClick={download}
              disabled={downloading}
              className="disabled:cursor-progress"
              title={
                item.download.kind === "dir"
                  ? `Download ${item.download.path} as a zip`
                  : `Download ${item.download.path}`
              }
            />
          </>
        )}
        {!narrow && onClose && <PaneButton icon={Cancel01Icon} onClick={onClose} title="Close the canvas" />}
      </PaneHead>
      <div className="relative flex min-h-0 flex-1">
        {route && (
          <div className="absolute inset-0 z-2 bg-background">
            <Gallery
              route={route}
              onRoute={setBrowsing}
              sessions={sessions}
              rev={filesRev}
              onOpen={pick}
              onMoved={(session, source, from, to) => onMoved?.(session, source, from, to)}
            />
          </div>
        )}
        <div className="relative min-w-0 flex-1">
          {error && <PaneNote failed>{error}</PaneNote>}
          {src && item ? (
            // Remounted on reload, when another file is opened, and when this
            // one is opened again or rewritten (`rev`).
            <View key={`${src}#${reloads}#${item.rev ?? 0}`} src={src} item={item} />
          ) : (
            !error && (
              <PaneNote>
                {item ? "Loading…" : "Pick a file to show it here."}
              </PaneNote>
            )
          )}
        </div>
      </div>
    </div>
  )
}

function View({ src, item }: { src: string; item: CanvasItem }) {
  const viewer: Viewer = viewerFor(item.path) ?? "frame"

  switch (viewer) {
    case "image":
      return <ImageView src={src} alt={item.title} />
    case "video":
      return (
        <Media>
          <video src={src} controls playsInline preload="metadata" className="max-h-full max-w-full object-contain" />
        </Media>
      )
    case "audio":
      return (
        <Media>
          <audio src={src} controls preload="metadata" className="w-[min(32rem,90%)]" />
        </Media>
      )
    case "markdown":
    case "table":
    case "text":
      return <TextView src={src} viewer={viewer} path={item.path} />
    case "frame":
      // Chrome will not start its PDF viewer in a sandboxed frame. A PDF needs
      // none: the viewer is the browser's own, and the server's `nosniff`
      // keeps a `.pdf` that is really HTML from running as a page.
      return (
        <iframe
          src={src}
          title={item.title}
          sandbox={
            /\.pdf$/i.test(item.path)
              ? undefined
              : "allow-scripts allow-forms allow-popups allow-modals allow-downloads"
          }
          allow="autoplay; fullscreen"
          // White, not the app's background: pages, PDFs and plain text are
          // written to be read on white, and a transparent page would
          // otherwise be dark on dark.
          className="absolute inset-0 size-full border-0 bg-white"
          referrerPolicy="no-referrer"
        />
      )
  }
}

/** Images and media: centred by margin rather than by the flexbox, so that an
 * image at its actual size still scrolls to its top-left corner. */
function Media({ children }: { children: ReactNode }) {
  return <div className="absolute inset-0 flex overflow-auto bg-background *:m-auto">{children}</div>
}

// Behind an image, so a transparent PNG or a black-line SVG shows.
const CHECKER = "repeating-conic-gradient(#e8e8e8 0 25%, #fff 0 50%) 0 0 / 16px 16px"

/** Fitted to the pane; a click toggles its actual size, scrolled. */
function ImageView({ src, alt }: { src: string; alt: string }) {
  const [actual, setActual] = useState(false)
  return (
    <Media>
      <img
        src={src}
        alt={alt}
        style={{ background: CHECKER }}
        className={"block " + (actual ? "cursor-zoom-out" : "max-h-full max-w-full cursor-zoom-in object-contain")}
        onClick={() => setActual((a) => !a)}
        title={actual ? "Fit to the pane" : "Actual size"}
      />
    </Media>
  )
}

// Past this, a text file is shown cut short: a multi-megabyte log rendered
// as one element would stall the page, and the download has all of it.
const TEXT_LIMIT = 1_000_000
const TABLE_ROWS = 2000

function TextView({ src, viewer, path }: { src: string; viewer: Viewer; path: string }) {
  const [text, setText] = useState<string | null>(null)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let live = true
    fetch(src, { referrerPolicy: "no-referrer" })
      .then(async (res) => {
        if (!res.ok) throw new Error(`${res.status}`)
        return res.text()
      })
      .then(
        (t) => live && setText(t),
        (e: Error) => live && setError(`could not load: ${e.message}`),
      )
    return () => {
      live = false
    }
  }, [src])

  if (error) return <PaneNote failed>{error}</PaneNote>
  if (text === null) return <PaneNote>Loading…</PaneNote>

  const cut = text.length > TEXT_LIMIT
  const shown = cut ? text.slice(0, TEXT_LIMIT) : text
  return (
    // Markdown, tables and text, in the app's own colours and type.
    <div className="absolute inset-0 overflow-auto px-5 pt-4 pb-8 font-sans">
      {viewer === "markdown" ? (
        <div className="mx-auto max-w-[52rem]">
          <Markdown text={shown} />
        </div>
      ) : viewer === "table" ? (
        <Table text={shown} tsv={path.toLowerCase().endsWith(".tsv")} />
      ) : (
        <pre className="m-0 font-mono text-[0.8rem] leading-normal wrap-anywhere whitespace-pre-wrap">
          {pretty(shown, path)}
        </pre>
      )}
      {cut && <PaneNote>Cut short at 1 MB. Download for the rest.</PaneNote>}
    </div>
  )
}

function pretty(text: string, path: string): string {
  if (!path.toLowerCase().endsWith(".json")) return text
  try {
    return JSON.stringify(JSON.parse(text), null, 2)
  } catch {
    return text
  }
}

function Table({ text, tsv }: { text: string; tsv: boolean }) {
  const rows = useMemo(() => {
    const rows = tsv ? text.split(/\r?\n/).map((l) => l.split("\t")) : parseCsv(text)
    while (rows.length && rows[rows.length - 1].every((c) => c === "")) rows.pop()
    return rows
  }, [text, tsv])
  if (!rows.length) return <PaneNote>Empty.</PaneNote>

  const [head, ...body] = rows
  return (
    // The canvas itself scrolls a wide table, so its header can stick.
    <div>
      <table className="border-collapse text-sm [&_td]:border [&_td]:px-2.5 [&_td]:py-1 [&_td]:align-top [&_th]:sticky [&_th]:-top-4 [&_th]:border [&_th]:bg-muted [&_th]:px-2.5 [&_th]:py-1 [&_th]:text-left [&_th]:font-medium [&_th]:whitespace-nowrap [&_th]:text-muted-foreground">
        <thead>
          <tr>
            {head.map((cell, i) => (
              <th key={i}>{cell}</th>
            ))}
          </tr>
        </thead>
        <tbody>
          {body.slice(0, TABLE_ROWS).map((row, r) => (
            <tr key={r}>
              {row.map((cell, c) => (
                <td key={c}>{cell}</td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
      {body.length > TABLE_ROWS && (
        <PaneNote>
          First {TABLE_ROWS} of {body.length} rows. Download for the rest.
        </PaneNote>
      )}
    </div>
  )
}

/** RFC 4180: quoted fields may hold commas, newlines and doubled quotes. */
function parseCsv(text: string): string[][] {
  const rows: string[][] = []
  let row: string[] = []
  let field = ""
  let quoted = false
  for (let i = 0; i < text.length; i++) {
    const ch = text[i]
    if (quoted) {
      if (ch === '"' && text[i + 1] === '"') {
        field += '"'
        i++
      } else if (ch === '"') quoted = false
      else field += ch
    } else if (ch === '"' && field === "") quoted = true
    else if (ch === ",") {
      row.push(field)
      field = ""
    } else if (ch === "\n" || ch === "\r") {
      if (ch === "\r" && text[i + 1] === "\n") i++
      row.push(field)
      rows.push(row)
      row = []
      field = ""
    } else field += ch
  }
  if (field !== "" || row.length) {
    row.push(field)
    rows.push(row)
  }
  return rows
}
