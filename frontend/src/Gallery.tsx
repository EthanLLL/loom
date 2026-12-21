import { BrowserIcon, File01Icon, FileScriptIcon, FileTextIcon, Folder01Icon, Image01Icon, MoreHorizontalIcon, MusicNote01Icon, PlayIcon, Video01Icon, Xls01Icon } from "@hugeicons/core-free-icons"
import { HugeiconsIcon, type IconSvgElement } from "@hugeicons/react"
import { useEffect, useRef, useState } from "react"
import {
  canvasBase,
  deleteAgentOutputOrAttachment,
  downloadAgentOutput,
  downloadAgentZip,
  downloadAttachment,
  renameAgentOutputOrAttachment,
  sessionTree,
  type AgentInfo,
} from "./api"
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { Confirm, RenameInput } from "./Confirm"
import { buildAlbum, canvasItemFor, coverOf, itemName, pictured, type Album, type GalleryItem } from "./gallery"
import { viewerFor, type CanvasItem, type Viewer } from "./canvasItems"
import { PaneNote } from "./Pane"

/** Where the canvas's files are: every album, one session's, or a folder in it. */
export type GalleryRoute =
  | { level: "albums" }
  | { level: "album"; session: string }
  | { level: "folder"; session: string; name: string }

/**
 * The canvas's files, as Photos shows them (and the iOS app): every
 * session's an album, its card the newest picture in it, from the summary's
 * `media`, so the page lists nothing to draw them; an album is a row of its
 * folders over a grid of what is at its top, uploads and outputs together,
 * newest first; a folder is a grid of everything under it. A click opens an
 * item in the canvas, or downloads what the canvas cannot show.
 *
 * An album is listed when opened and again when its `media` revision moves
 * (pushed, so an open one follows a turn's outputs and an upload) or `rev`
 * does; what was listed is kept for the page's life, so going back is
 * instant.
 */
export function Gallery({
  route,
  onRoute,
  sessions,
  rev,
  onOpen,
  onMoved,
}: {
  route: GalleryRoute
  onRoute: (route: GalleryRoute) => void
  sessions: AgentInfo[]
  rev: number
  onOpen: (item: CanvasItem) => void
  onMoved: (session: string, source: "output" | "files", from: string, to: string | null) => void
}) {
  if (route.level === "albums") return <GalleryAlbums sessions={sessions} onRoute={onRoute} />
  const session = sessions.find((s) => s.id === route.session)
  return (
    <GalleryAlbum
      key={route.session}
      session={route.session}
      folder={route.level === "folder" ? route.name : null}
      mediaRev={session?.media?.rev ?? session?.seq ?? 0}
      rev={rev}
      onRoute={onRoute}
      onOpen={onOpen}
      onMoved={onMoved}
    />
  )
}

// ── The albums ──────────────────────────────────────────────────────────

function GalleryAlbums({ sessions, onRoute }: { sessions: AgentInfo[]; onRoute: (route: GalleryRoute) => void }) {
  // A Loom without `media` says nothing of what a session holds: all of them.
  const shown = sessions.filter((s) => (s.media?.count ?? 1) > 0)
  if (!shown.length) return <PaneNote>No files yet.</PaneNote>
  return (
    <div className="absolute inset-0 overflow-auto p-4 font-sans">
      <div className="grid grid-cols-[repeat(auto-fill,minmax(9rem,1fr))] gap-x-3.5 gap-y-4">
        {shown.map((s) => (
          <button
            key={s.id}
            className="group min-w-0 cursor-pointer text-left"
            onClick={() => onRoute({ level: "album", session: s.id })}
          >
            <div className="relative aspect-square overflow-hidden rounded-lg bg-muted transition-opacity group-hover:opacity-90">
              {s.media?.cover ? (
                <GalleryThumb
                  session={s.id}
                  source={s.media.cover.section}
                  path={s.media.cover.path}
                  mtime={s.media.cover.mtime}
                  video={pictured(s.media.cover.path) === "video"}
                />
              ) : (
                <GalleryMark icon={Image01Icon} />
              )}
            </div>
            <div className="mt-1.5 truncate text-sm font-medium text-foreground">{s.title || s.id}</div>
            {s.media && <div className="text-sm text-muted-foreground tabular-nums">{s.media.count}</div>}
          </button>
        ))}
      </div>
    </div>
  )
}

// ── An album, or a folder in it ─────────────────────────────────────────

// Listed albums, kept for the page's life, with the revision each is of.
const albums = new Map<string, { at: string; album: Album }>()

function GalleryAlbum({
  session,
  folder,
  mediaRev,
  rev,
  onRoute,
  onOpen,
  onMoved,
}: {
  session: string
  folder: string | null
  mediaRev: number
  rev: number
  onRoute: (route: GalleryRoute) => void
  onOpen: (item: CanvasItem) => void
  onMoved: (session: string, source: "output" | "files", from: string, to: string | null) => void
}) {
  const at = `${mediaRev}/${rev}`
  const [album, setAlbum] = useState<Album | null>(() => albums.get(session)?.album ?? null)
  const [error, setError] = useState<string | null>(null)
  // Listed again after a rename or a delete here.
  const [changes, setChanges] = useState(0)

  useEffect(() => {
    const kept = albums.get(session)
    if (kept && kept.at === at && changes === 0) {
      setAlbum(kept.album)
      return
    }
    let live = true
    sessionTree(session).then(
      (tree) => {
        const built = buildAlbum(session, tree)
        albums.set(session, { at, album: built })
        if (!live) return
        setAlbum(built)
        setError(null)
      },
      (e: Error) => live && setError(e.message),
    )
    return () => {
      live = false
    }
  }, [session, at, changes])

  if (error && !album) return <PaneNote failed>{error}</PaneNote>
  if (!album) return <PaneNote>Loading…</PaneNote>

  const items = folder === null ? album.items : (album.folders.find((f) => f.name === folder)?.items ?? [])
  const folders = folder === null ? album.folders : []
  const moved = (item: GalleryItem, to: string | null) => {
    onMoved(session, item.source, item.path, to)
    setChanges((n) => n + 1)
  }

  return (
    <div className="absolute inset-0 overflow-auto pb-6 font-sans">
      {folders.length > 0 && (
        <>
          <GalleryHeading>Folders</GalleryHeading>
          <div className="flex gap-3 overflow-x-auto px-4 pb-2">
            {folders.map((f) => {
              const cover = coverOf(f.items)
              return (
                <button
                  key={f.name}
                  className="group w-32 shrink-0 cursor-pointer text-left"
                  onClick={() => onRoute({ level: "folder", session, name: f.name })}
                >
                  <div className="relative size-32 overflow-hidden rounded-lg bg-muted transition-opacity group-hover:opacity-90">
                    {cover ? (
                      <GalleryThumb
                        session={session}
                        source={cover.source}
                        path={cover.path}
                        mtime={cover.mtime}
                        video={pictured(cover.path) === "video"}
                      />
                    ) : (
                      <GalleryMark icon={Folder01Icon} />
                    )}
                  </div>
                  <div className="mt-1.5 truncate text-sm font-medium text-foreground">{f.name}</div>
                  <div className="text-sm text-muted-foreground tabular-nums">{f.items.length}</div>
                </button>
              )
            })}
          </div>
          {items.length > 0 && <GalleryHeading>Files</GalleryHeading>}
        </>
      )}
      {items.length === 0 && folders.length === 0 && <PaneNote>No files yet.</PaneNote>}
      <div className="grid grid-cols-[repeat(auto-fill,minmax(7.5rem,1fr))] gap-0.5">
        {items.map((item) => (
          <GalleryTile key={`${item.source}:${item.path}`} item={item} onOpen={onOpen} onMoved={(to) => moved(item, to)} />
        ))}
      </div>
    </div>
  )
}

function GalleryHeading({ children }: { children: string }) {
  return <div className="px-4 pt-4 pb-2 text-base font-semibold text-foreground">{children}</div>
}

/** One square: its picture, or what it is and its name; a menu on hover. */
function GalleryTile({
  item,
  onOpen,
  onMoved,
}: {
  item: GalleryItem
  onOpen: (item: CanvasItem) => void
  onMoved: (to: string | null) => void
}) {
  const [renaming, setRenaming] = useState(false)
  const [asking, setAsking] = useState(false)
  const name = itemName(item)
  const picture = item.page ? null : pictured(item.path)

  const download = () =>
    void (item.source === "files"
      ? downloadAttachment(item.session, item.path)
      : item.page
        ? downloadAgentZip(item.session, item.path)
        : downloadAgentOutput(item.session, item.path)
    ).catch(() => {})

  const open = () => {
    const shown = canvasItemFor(item)
    if (shown) onOpen(shown)
    else download()
  }

  const rename = async (to: string | null) => {
    if (to === null) return setRenaming(false)
    const { path } = await renameAgentOutputOrAttachment(item.session, item.source, item.path, to)
    setRenaming(false)
    onMoved(path)
  }

  return (
    <div className="group/tile relative aspect-square overflow-hidden bg-muted" title={`${item.path}`}>
      <button className="absolute inset-0 cursor-pointer" onClick={open} aria-label={name}>
        {picture ? (
          <GalleryThumb session={item.session} source={item.source} path={item.path} mtime={item.mtime} video={picture === "video"} />
        ) : (
          <GalleryMark icon={item.page ? BrowserIcon : iconFor(name)} label={name} />
        )}
        {picture === "video" && (
          <HugeiconsIcon icon={PlayIcon} className="absolute bottom-1.5 left-1.5 size-4 text-white drop-shadow" />
        )}
      </button>
      {renaming && (
        <div className="absolute inset-x-1 bottom-1 rounded-md bg-background p-1 shadow">
          <RenameInput value={name} onDone={rename} />
        </div>
      )}
      <div className="invisible absolute top-1 right-1 group-hover/tile:visible pointer-coarse:visible">
        <DropdownMenu>
          <DropdownMenuTrigger
            render={<Button variant="secondary" size="icon-xs" className="opacity-90 shadow" title="More" />}
          >
            <HugeiconsIcon icon={MoreHorizontalIcon} />
          </DropdownMenuTrigger>
          <DropdownMenuContent align="end" className="w-40">
            <DropdownMenuItem onClick={download}>{item.page ? "Download as zip" : "Download"}</DropdownMenuItem>
            <DropdownMenuItem onClick={() => setRenaming(true)}>Rename</DropdownMenuItem>
            <DropdownMenuItem variant="destructive" onClick={() => setAsking(true)}>
              Delete
            </DropdownMenuItem>
          </DropdownMenuContent>
        </DropdownMenu>
      </div>
      {asking && (
        <Confirm
          title={`Delete ${name}?`}
          detail={
            item.page
              ? `The page ${item.path} and everything in it. This cannot be undone.`
              : `${item.path} — this cannot be undone.`
          }
          onYes={async () => {
            await deleteAgentOutputOrAttachment(item.session, item.source, item.path)
            onMoved(null)
          }}
          onClose={() => setAsking(false)}
        />
      )}
    </div>
  )
}

/** An icon and a name, for what has no picture of itself. */
function GalleryMark({ icon, label }: { icon: IconSvgElement; label?: string }) {
  return (
    <div className="flex size-full flex-col items-center justify-center gap-1.5 px-2 text-muted-foreground">
      <HugeiconsIcon icon={icon} className="size-6" />
      {label && <span className="line-clamp-2 text-center text-xs wrap-anywhere text-foreground">{label}</span>}
    </div>
  )
}

/**
 * A file as its own picture, from the canvas's signed address (an `img`
 * cannot send the login): asked for only once it scrolls into view, as an
 * album of 600 cards would otherwise sign 600 sessions at once. A video's
 * first frame is the browser's.
 */
function GalleryThumb({
  session,
  source,
  path,
  mtime,
  video,
}: {
  session: string
  source: "output" | "files"
  path: string
  mtime: number
  video?: boolean
}) {
  const box = useRef<HTMLDivElement>(null)
  const [seen, setSeen] = useState(false)
  const [src, setSrc] = useState<string | null>(null)

  useEffect(() => {
    const el = box.current
    if (!el || seen) return
    const watch = new IntersectionObserver(
      (entries) => {
        if (entries.some((e) => e.isIntersecting)) setSeen(true)
      },
      { rootMargin: "200px" },
    )
    watch.observe(el)
    return () => watch.disconnect()
  }, [seen])

  useEffect(() => {
    if (!seen) return
    let live = true
    canvasBase(session).then(
      (base) => {
        if (!live) return
        const name = source === "files" ? (path.split("/").pop() ?? path) : path
        // The mtime keeps a rewritten file from showing its old self.
        setSrc((source === "files" ? base.files : base.output) + name.split("/").map(encodeURIComponent).join("/") + `?v=${mtime}`)
      },
      () => {},
    )
    return () => {
      live = false
    }
  }, [seen, session, source, path, mtime])

  return (
    <div ref={box} className="absolute inset-0">
      {src &&
        (video ? (
          <video src={`${src}#t=0.1`} preload="metadata" muted playsInline className="size-full object-cover" />
        ) : (
          <img src={src} alt="" loading="lazy" decoding="async" className="size-full object-cover" />
        ))}
    </div>
  )
}

const ICONS: Record<Viewer, IconSvgElement> = {
  image: Image01Icon,
  video: Video01Icon,
  audio: MusicNote01Icon,
  markdown: FileTextIcon,
  table: Xls01Icon,
  text: FileScriptIcon,
  frame: BrowserIcon,
}

function iconFor(name: string): IconSvgElement {
  if (/\.(xlsx?|numbers)$/i.test(name)) return Xls01Icon
  if (/\.(docx?|pdf|pptx?|key)$/i.test(name)) return FileTextIcon
  const viewer = viewerFor(name)
  return viewer ? ICONS[viewer] : File01Icon
}
