import { ArrowLeft01Icon, Cancel01Icon, PlusSignIcon } from "@hugeicons/core-free-icons"
import { lazy, Suspense, useEffect, useRef, useState } from "react"
import { Button } from "@/components/ui/button"
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu"
import { BackendIcon } from "./BackendIcon"
import { Canvas } from "./Canvas"
import { moved, touches, type CanvasItem } from "./canvasItems"
import { Confirm } from "./Confirm"
import { Chat } from "./Chat"
import { Composer } from "./chat/Composer"
import { ChatHeader } from "./chat/Header"
import { Apps } from "./Apps"
import { Desk } from "./Desk"
import {
  close,
  current,
  focus,
  focused,
  keyOf,
  leaves,
  place,
  prune,
  setFull,
  spaceOf,
  useDesk,
  winOf,
  type Desk as DeskState,
  type Leaf,
  type Side,
  type Space,
  type Win,
} from "./desk"
import type { Drag } from "./drag"
import { filed, ROOT } from "./directories"
import { Login } from "./Login"
import { MovePicker } from "./MovePicker"
import { PaneButton, PaneHead, PaneTitle, WindowButtons } from "./Pane"
import { usePush, useVisible } from "./push"
import { Search } from "./Search"
import { SettingsDialog } from "./Settings"
import { DevicesDialog } from "./Devices"
import { Sidebar } from "./Sidebar"
import { SidebarProvider } from "@/components/ui/sidebar"
// noVNC is only for the browser window, and xterm for the terminals: each
// loads when the first such window opens.
const Browser = lazy(() => import("./Browser").then((m) => ({ default: m.Browser })))
const Desktop = lazy(() => import("./Desktop").then((m) => ({ default: m.Desktop })))
const Terminal = lazy(() => import("./Terminal").then((m) => ({ default: m.Terminal })))
import { useLobby } from "./useLobby"
import { ViewportReadout } from "./ViewportReadout"
import { useCompact, useNarrow } from "./useNarrow"
import {
  createAgent,
  createSession,
  deleteAgent,
  deleteSession,
  checkAuth,
  renameAgent,
  getToken,
  listSessions,
  moveAgent,
  moveDirectory,
  onUnauthorized,
  type AgentBackend,
  type Device,
} from "./api"
import { dropSocket } from "./socket"

const SIDEBAR_KEY = "loom_sidebar_open"
const CANVAS_KEY = "loom_canvas"

function loadCanvases(): Record<string, CanvasItem> {
  try {
    return JSON.parse(localStorage.getItem(CANVAS_KEY) ?? "{}")
  } catch {
    return {}
  }
}

function takeSessionParam(): string | null {
  const url = new URL(window.location.href)
  const id = url.searchParams.get("session")
  if (id) {
    url.searchParams.delete("session")
    history.replaceState(null, "", url.pathname + url.search + url.hash)
  }
  return id
}

// A window popped out of the desk: `?window=` names it, and the page shows
// it alone. Kept in the address bar, so a reload shows it again.
const popped = (() => {
  const key = new URLSearchParams(location.search).get("window")
  return key ? winOf(key) : null
})()

// Into a browser window of its own, as big as it was on the desk; named by
// it, so popping it out again brings that one back rather than a second.
function popOut(key: string, size: { width: number; height: number }): boolean {
  const url = new URL(location.href)
  url.search = new URLSearchParams({ window: key }).toString()
  url.hash = ""
  // Wider than a phone's, for the desktop's bar.
  const w = Math.round(Math.max(720, size.width))
  const h = Math.round(Math.max(360, size.height))
  return window.open(url, `loom-window:${key}`, `popup,width=${w},height=${h}`) !== null
}

const chatKey = (session: string) => keyOf({ kind: "chat", session })
const canvasKey = (session: string) => keyOf({ kind: "canvas", session })

/**
 * The conversation a session picked in the sidebar replaces: the one being
 * worked in, or the last one that was.
 */
function chatIn(space: Space): Leaf | null {
  const all = leaves(space.root)
  const top = focused(space)
  const chats = all.filter((l) => l.win.kind === "chat")
  return (
    chats.find((l) => l.id === top) ??
    space.recent.map((k) => chats.find((l) => l.id === k)).find((l) => l !== undefined) ??
    chats[0] ??
    null
  )
}

/**
 * Where a window opened by a click goes: at the desk's far end, along its
 * longer side — the right on a landscape screen, the bottom on a portrait
 * one (a foldable held upright). A drop goes where it was aimed instead.
 */
function endOfDesk(): Side {
  return matchMedia("(orientation: portrait)").matches ? "bottom" : "right"
}

function App() {
  const [authed, setAuthed] = useState(!!getToken())
  // Pushed by the server as sessions change; see `useLobby`.
  const push = usePush(authed)
  const visible = useVisible()
  // A popped-out window is never a phone's, however small it is made: it has
  // no conversation to go back to, its close closes it.
  const narrow = useNarrow() && !popped
  const compact = useCompact()
  const [drawerOpen, setDrawerOpen] = useState(false)

  // ── The desk ─────────────────────────────────────────────────────────────
  //
  // Every window — conversations, canvases, terminals, the browser, the apps,
  // a device's screen — tiled across the desk, in workspaces; see desk.ts.
  const [desk, setDesk] = useDesk(popped)
  const here = current(desk)
  const shown = leaves(here.root)
  const top = focused(here)
  const topLeaf = shown.find((l) => l.id === top) ?? null
  const maximized = !narrow && here.full !== null && shown.some((l) => l.id === here.full)
  // Whose window is being worked in: a conversation's, or its canvas's.
  const activeId =
    topLeaf && (topLeaf.win.kind === "chat" || topLeaf.win.kind === "canvas")
      ? topLeaf.win.session
      : (() => {
          const c = chatIn(here)
          return c && c.win.kind === "chat" ? c.win.session : null
        })()
  // The conversations in front of the user: the page shown, and on a phone
  // the one window it has room for, the drawer shut; one maximized, only it.
  const onScreen = (key: string) =>
    narrow ? key === top && !drawerOpen : maximized ? key === here.full : shown.some((l) => l.id === key)
  const watched = visible
    ? shown.flatMap((l) => (l.win.kind === "chat" && onScreen(l.id) ? [l.win.session] : []))
    : []

  // Opened from a notification: `?session=` names the session to show, and
  // goes from the address bar once read.
  const [asked] = useState(takeSessionParam)
  const {
    sessions,
    devices,
    apps,
    directoryOrder,
    orderDirectories,
    upsertDevice,
    loaded,
    upsert,
    drop,
    search,
  } = useLobby(authed, push.endpoint ? { endpoint: push.endpoint, sessions: watched } : null)

  // The token outlives the app now (see `getToken`), so a stored one can be
  // dead. Checked once on open, and any 401 later lands here too.
  useEffect(() => {
    onUnauthorized(() => {
      dropSocket()
      setAuthed(false)
    })
    void checkAuth()
  }, [])

  // Remembered, because you collapse it once and want it to stay collapsed
  // across reloads. Desktop only: on a phone the sidebar is a drawer over the
  // chat, which starts closed and closes again once you pick something.
  const [sidebarOpen, setSidebarOpen] = useState(
    () => localStorage.getItem(SIDEBAR_KEY) !== "0",
  )
  // Short of room (`compact`), the sidebar gives way once there is more than
  // one window, without forgetting it was open: it comes back as they go.
  // Opened again meanwhile, it stays until the next window comes.
  const crowded = compact && shown.length > 1
  const [peek, setPeek] = useState(false)
  useEffect(() => setPeek(false), [shown.length])

  const [settingsOpen, setSettingsOpen] = useState(false)
  const [devicesOpen, setDevicesOpen] = useState(false)

  // Esc gives a maximized window back its neighbours, except from a shell,
  // where Esc is the editor's.
  useEffect(() => {
    if (!maximized) return
    const onKey = (e: KeyboardEvent) => {
      // Not from a shell, where Esc is the editor's, nor one something else
      // took already (a rename box putting the old name back).
      if (e.key !== "Escape" || e.defaultPrevented) return
      if ((e.target as Element | null)?.closest?.(".terminal-pane")) return
      setDesk((d) => setFull(d, null))
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [maximized])
  const toggleFull = (key: string) => setDesk((d) => setFull(d, current(d).full === key ? null : key))
  const closeWin = (key: string) => setDesk((d) => close(d, key))
  // A popped-out window is told apart from the others by its name.
  useEffect(() => {
    if (!popped) return
    const name =
      popped.kind === "canvas"
        ? sessions.find((s) => s.id === popped.session)?.title
        : popped.kind === "desktop"
          ? devices.find((d) => d.id === popped.device)?.name
          : popped.kind === "terminal"
            ? "Terminal"
            : popped.kind === "browser"
              ? "Browser"
              : popped.kind === "apps"
                ? "Apps"
                : undefined
    if (name) document.title = `${name} · Loom`
  }, [sessions, devices])
  // A popped-out window closed is its browser window closed.
  useEffect(() => {
    if (popped && shown.length === 0) window.close()
  }, [shown.length])

  // What each session's canvas shows. Per session and kept across switching
  // away (to the terminals, another session, a reload): coming back finds it
  // as it was. Replaced only when something new is opened in it.
  const [canvases, setCanvases] = useState(loadCanvases)
  useEffect(() => {
    // A popped-out window's copy would put back what the main one changed since.
    if (!popped) localStorage.setItem(CANVAS_KEY, JSON.stringify(canvases))
  }, [canvases])

  // A session's canvas shown: where it is if it is on the desk, else as a
  // new window at the desk's end.
  const showCanvas = (d: DeskState, sessionId: string): DeskState => {
    const key = canvasKey(sessionId)
    if (spaceOf(d, key)) return focus(d, key)
    return place(d, { kind: "canvas", session: sessionId }, null, endOfDesk())
  }

  // Opening is also reading again: a second click on a file rewritten since
  // the first shows what is there now.
  const openCanvas = (sessionId: string, item: CanvasItem) => {
    setCanvases((all) => ({ ...all, [sessionId]: { ...item, rev: Date.now() } }))
    setDesk((d) => showCanvas(d, sessionId))
  }
  // A turn rewrote what the canvas shows: read it again, without opening the
  // canvas if it is closed.
  const refreshCanvas = (sessionId: string, outputs: string[]) =>
    setCanvases((all) => {
      const item = all[sessionId]
      return item && touches(item, outputs)
        ? { ...all, [sessionId]: { ...item, rev: Date.now() } }
        : all
    })
  // Something renamed or deleted in the file tree: the canvas follows it to its
  // new name, or lets go of it.
  const followCanvas = (sessionId: string, source: "output" | "files", from: string, to: string | null) =>
    setCanvases((all) => {
      const item = all[sessionId]
      const next = item && moved(item, source, from, to)
      if (next === undefined) return all
      const { [sessionId]: _gone, ...rest } = all
      return next === null ? rest : { ...all, [sessionId]: { ...next, rev: Date.now() } }
    })
  // The sidebar's switch, for the session being worked in: its canvas off
  // the desk if it is on this workspace (on a phone, if it is the one
  // shown), else shown.
  const canvasShown = (sessionId: string) => {
    const key = canvasKey(sessionId)
    return shown.some((l) => l.id === key) && (!narrow || top === key)
  }
  const toggleCanvas = (sessionId: string) => {
    const key = canvasKey(sessionId)
    if (canvasShown(sessionId)) closeWin(key)
    else if (shown.some((l) => l.id === key)) setDesk((d) => focus(d, key))
    else setDesk((d) => place(d, { kind: "canvas", session: sessionId }, null, endOfDesk()))
  }
  // Bumped when a session's files may have changed, so the canvases' files
  // list them again.
  const [filesRev, setFilesRev] = useState(0)
  // A folder card clicked: the canvas opens on that folder's grid. `at`
  // makes a second click on the same folder open it again.
  const [reveal, setReveal] = useState<{ sessionId: string; path: string; at: number } | null>(null)
  const revealFolder = (sessionId: string, path: string) => {
    setReveal({ sessionId, path, at: Date.now() })
    setDesk((d) => showCanvas(d, sessionId))
  }
  // PTY session ids, the shells the server is running, oldest first.
  const [ptyIds, setPtyIds] = useState<string[]>([])
  // The device each one runs on, for those not on this server.
  const [ptyNodes, setPtyNodes] = useState<Record<string, string>>({})
  const openingTerminal = useRef(false)

  useEffect(() => {
    localStorage.setItem(SIDEBAR_KEY, sidebarOpen ? "1" : "0")
  }, [sidebarOpen])

  // ── Sessions ─────────────────────────────────────────────────────────────

  // A session's conversation brought up: where it is, if it is on the desk;
  // else in place of the conversation being worked in, or with none, at the
  // desk's end.
  const openSession = (id: string) =>
    setDesk((d) => {
      const key = chatKey(id)
      if (spaceOf(d, key)) return focus(d, key)
      const target = chatIn(current(d))
      return target ? place(d, { kind: "chat", session: id }, target.id, "center") : place(d, { kind: "chat", session: id }, null, endOfDesk())
    })

  // Once the list arrives: the session a notification named, or on a first
  // visit the newest. Windows of sessions that are gone — deleted here or on
  // another device — come off the desk.
  const started = useRef(false)
  useEffect(() => {
    if (!loaded) return
    const ids = new Set(sessions.map((s) => s.id))
    setDesk((d) => prune(d, (w) => (w.kind === "chat" || w.kind === "canvas" ? ids.has(w.session) : true)))
    if (started.current) return
    started.current = true
    if (asked && ids.has(asked)) openSession(asked)
    else if (desk.spaces.every((s) => s.root === null) && sessions[0]) openSession(sessions[0].id)
  }, [loaded, sessions])
  useEffect(() => {
    if (!loaded) return
    const ids = new Set(devices.map((d) => d.id))
    setDesk((d) => prune(d, (w) => w.kind !== "desktop" || ids.has(w.device)))
  }, [loaded, devices])

  // The backend is chosen here and never again: the conversation lives in that
  // engine's own store, so there is nothing to migrate if it changes.
  const create = async (backend: AgentBackend, profile?: string) => {
    const session = await createAgent(backend, profile)
    upsert(session)
    openSession(session.id)
    setDrawerOpen(false)
  }

  // The message a search hit names, for its session's chat to scroll to.
  const [focusMsg, setFocusMsg] = useState<{ sessionId: string; seq: number; at: number } | null>(null)
  const select = (id: string, seq?: number) => {
    setFocusMsg(seq === undefined ? null : { sessionId: id, seq, at: Date.now() })
    openSession(id)
    setDrawerOpen(false)
  }

  // A notification tapped while the app is already open: the worker names the
  // session rather than opening a second window.
  useEffect(() => {
    const onMessage = (e: MessageEvent) => {
      if (e.data?.type === "open-session" && typeof e.data.session === "string") {
        openSession(e.data.session)
        setDrawerOpen(false)
      }
    }
    navigator.serviceWorker?.addEventListener("message", onMessage)
    return () => navigator.serviceWorker?.removeEventListener("message", onMessage)
  }, [])

  // Asked first, always: the history does not come back. See `Confirm`.
  const [deleting, setDeleting] = useState<string | null>(null)
  const remove = (id: string) => setDeleting(id)
  const [renaming, setRenaming] = useState<string | null>(null)

  // ── Directories and search ───────────────────────────────────────────────
  //
  // Directories are prefixes on the sessions (see directories.ts); moving
  // something only rewrites them, and the lobby pushes the result.
  const [searching, setSearching] = useState(false)
  // A phone's "Move to directory", for this session.
  const [moving, setMoving] = useState<string | null>(null)
  const moveToDir = async (id: string, directory: string) => upsert(await moveAgent(id, directory))
  const openOver = (open: (on: boolean) => void) => {
    setDrawerOpen(false)
    open(true)
  }
  const renamed = async (id: string, title: string | null) => {
    if (title !== null) upsert(await renameAgent(id, title))
    setRenaming(null)
  }

  // ── Terminals ────────────────────────────────────────────────────────────
  //
  // Each a window of its own. One taken off the desk keeps running — the
  // shells are server-side — and comes back with the chat's terminal switch;
  // only its own close button ends it.

  // The shells the server is actually running, oldest first: a shell may have
  // been opened on another device, or have exited while nothing showed it.
  // Windows of the ones that are gone come off the desk.
  const syncTerminals = async (): Promise<string[] | null> => {
    const live = await listSessions().catch(() => null)
    if (live === null) return null
    const ids = [...live].sort((a, b) => a.created_at - b.created_at).map((s) => s.id)
    setPtyNodes(Object.fromEntries(live.flatMap((s) => (s.node ? [[s.id, s.node]] : []))))
    setPtyIds(ids)
    const alive = new Set(ids)
    setDesk((d) => prune(d, (w) => w.kind !== "terminal" || alive.has(w.pty)))
    return ids
  }

  // Up front, so the header's count is right before a terminal is opened.
  useEffect(() => {
    if (authed) void syncTerminals()
  }, [authed])

  // Shells running that no window shows, anywhere.
  const unshown = (d: DeskState, ids: string[]) => {
    const on = new Set(d.spaces.flatMap((s) => leaves(s.root)).map((l) => l.id))
    return ids.filter((id) => !on.has(keyOf({ kind: "terminal", pty: id })))
  }
  const terminalsHere = shown.filter((l) => l.win.kind === "terminal")
  // The sidebar's switch: this workspace's terminals off the desk, if it has
  // any; else every shell no window shows, a new one if there are none,
  // stacked beside the conversation — as the right-hand column was.
  const toggleTerminal = async () => {
    if (terminalsHere.length > 0) {
      if (narrow) setDesk((d) => focus(d, terminalsHere[0].id))
      else setDesk((d) => terminalsHere.reduce((d, l) => close(d, l.id), d))
      return
    }
    // Guarded against a double click: the second call would see no shells
    // yet and spawn one nobody asked for.
    if (openingTerminal.current) return
    openingTerminal.current = true
    try {
      const ids = (await syncTerminals()) ?? ptyIds
      let free = unshown(desk, ids)
      if (free.length === 0) {
        const s = await createSession("terminal")
        setPtyIds((all) => [...all, s.id])
        free = [s.id]
      }
      setDesk((d) =>
        free.reduce<DeskState>(
          (d, id, i) =>
            i === 0
              ? place(d, { kind: "terminal", pty: id }, null, endOfDesk())
              : place(d, { kind: "terminal", pty: id }, keyOf({ kind: "terminal", pty: free[i - 1] }), "bottom"),
          d,
        ),
      )
      setDesk((d) => focus(d, keyOf({ kind: "terminal", pty: free[0] })))
    } finally {
      openingTerminal.current = false
    }
  }

  // On this server, or on one of the user's devices; under `below` (its own
  // button on a terminal), else at the desk's end.
  const startTerminal = async (node?: string) => {
    const session = await createSession("terminal", node).catch(() => null)
    if (!session) return null
    if (session.node) setPtyNodes((nodes) => ({ ...nodes, [session.id]: session.node! }))
    setPtyIds((ids) => [...ids, session.id])
    return session.id
  }
  const addTerminal = async (node?: string, below?: string) => {
    const id = await startTerminal(node)
    if (!id) return
    setDesk((d) =>
      below ? place(d, { kind: "terminal", pty: id }, below, "bottom") : place(d, { kind: "terminal", pty: id }, null, endOfDesk()),
    )
  }
  const onlineDevices = devices.filter((d) => d.online)

  // From the Devices dialog, which gets out of the way of what was asked for.
  const connectDevice = (d: Device) => {
    setDevicesOpen(false)
    if (narrow) setDrawerOpen(false)
    const key = keyOf({ kind: "desktop", device: d.id })
    setDesk((desk) => (shown.some((l) => l.id === key) ? focus(desk, key) : place(desk, { kind: "desktop", device: d.id }, null, endOfDesk())))
  }
  const deviceTerminal = async (d: Device) => {
    setDevicesOpen(false)
    if (narrow) setDrawerOpen(false)
    await addTerminal(d.name)
  }

  // A shell that exited: off the list and the desk.
  const dropTerminal = (id: string) => {
    setPtyIds((ids) => ids.filter((p) => p !== id))
    closeWin(keyOf({ kind: "terminal", pty: id }))
  }

  const closeTerminal = async (id: string) => {
    dropTerminal(id)
    await deleteSession(id).catch(() => {})
  }

  // The browser and the apps are opened from the sidebar's foot: shown, or
  // off this workspace if they are on it (on a phone, if they are what it
  // shows).
  const toggleOne = (win: Win) => {
    if (narrow) setDrawerOpen(false)
    const key = keyOf(win)
    const on = shown.some((l) => l.id === key)
    if (on && (!narrow || top === key)) closeWin(key)
    else setDesk((d) => (on ? focus(d, key) : place(d, win, null, endOfDesk())))
  }
  const isOn = (kind: "browser" | "apps") => shown.some((l) => l.id === kind) && (!narrow || top === kind)

  // ── Dropped on the desk ──────────────────────────────────────────────────
  //
  // Beside a window, in its place, or along the desk's edge.
  const dropped = async (drag: Drag, target: string | null, side: Side) => {
    if ("move" in drag) {
      const key = drag.move
      setDesk((d) => {
        const leaf = d.spaces.flatMap((s) => leaves(s.root)).find((l) => l.id === key)
        return leaf ? place(d, leaf.win, target, side, "half") : d
      })
    } else if ("open" in drag) {
      const win = drag.open
      if (win.kind === "canvas" && drag.item) {
        const item = drag.item
        setCanvases((all) => ({ ...all, [win.session]: { ...item, rev: Date.now() } }))
      }
      setDesk((d) => place(d, win, target, side, "half"))
    } else {
      const ids = (await syncTerminals()) ?? ptyIds
      const id = unshown(desk, ids)[0] ?? (await startTerminal())
      if (id) setDesk((d) => place(d, { kind: "terminal", pty: id }, target, side, "half"))
    }
  }

  if (!authed) return <Login onSuccess={() => setAuthed(true)} />
  if (!loaded)
    return (
      <div className="flex h-full items-center justify-center bg-background font-sans text-muted-foreground">
        Connecting…
      </div>
    )

  const titleOf = (id: string) => {
    const s = sessions.find((s) => s.id === id)
    return s?.title ?? id
  }
  // On a phone each window covers the screen and its back button returns to
  // the conversation: the one it belongs to, or the last one worked in.
  // With none on this workspace, the drawer, to pick one.
  const backToChat = (sessionId?: string) => {
    if (sessionId) return openSession(sessionId)
    const chat = chatIn(here)
    if (chat) setDesk((d) => focus(d, chat.id))
    else setDrawerOpen(true)
  }

  const renderWin = (leaf: Leaf, on: boolean) => {
    const key = leaf.id
    const win = leaf.win
    const full = here.full === key && maximized
    switch (win.kind) {
      case "chat": {
        const session = sessions.find((s) => s.id === win.session)
        if (!session) return null
        return (
          <Chat
            session={session}
            onOpenCanvas={(item) => openCanvas(session.id, item)}
            onRevealFolder={(path) => revealFolder(session.id, path)}
            focus={focusMsg?.sessionId === session.id ? focusMsg : null}
            looking={on && onScreen(key)}
            onFilesChanged={(outputs) => {
              setFilesRev((n) => n + 1)
              refreshCanvas(session.id, outputs)
            }}
            header={({ session, transcript, rename }) => (
              <ChatHeader
                session={session}
                transcript={transcript}
                onRename={rename}
                maximized={full}
                onToggleMaximized={() => toggleFull(key)}
                onClose={() => closeWin(key)}
              />
            )}
            composer={({ session, busy, attachments, send, interrupt }) => (
              <Composer
                sessionId={session.id}
                backend={session.backend}
                profile={session.profile ?? null}
                model={session.model ?? null}
                busy={busy}
                attachments={attachments}
                onSubmit={send}
                onInterrupt={interrupt}
              />
            )}
          />
        )
      }
      case "canvas":
        return (
          <Canvas
            sessionId={win.session}
            item={canvases[win.session] ?? null}
            filesRev={filesRev}
            onOpen={(item) => openCanvas(win.session, item)}
            narrow={narrow}
            onBack={() => backToChat(win.session)}
            maximized={full}
            onToggleMaximized={() => toggleFull(key)}
            sessions={sessions}
            reveal={reveal?.sessionId === win.session ? reveal : null}
            onMoved={followCanvas}
            owner={titleOf(win.session)}
            onClose={() => closeWin(key)}
          />
        )
      case "browser":
        return (
          <Suspense fallback={null}>
            <Browser narrow={narrow} maximized={full} onToggleMaximized={() => toggleFull(key)} onClose={() => closeWin(key)} />
          </Suspense>
        )
      case "apps":
        return (
          <Apps apps={apps} narrow={narrow} maximized={full} onToggleMaximized={() => toggleFull(key)} onClose={() => closeWin(key)} />
        )
      case "desktop": {
        // Mounted only while shown, as the browser is: a hidden window holds
        // no line open to the device.
        const device = devices.find((d) => d.id === win.device)
        if (!device || !on) return null
        return (
          <Suspense fallback={null}>
            <Desktop
              device={device}
              narrow={narrow}
              maximized={full}
              onToggleMaximized={() => toggleFull(key)}
              onClose={() => closeWin(key)}
            />
          </Suspense>
        )
      }
      case "terminal": {
        const id = win.pty
        return (
          <div className="terminal-pane flex min-h-0 flex-1 flex-col overflow-hidden">
            <PaneHead
              title={
                <>
                  {narrow && <PaneButton icon={ArrowLeft01Icon} onClick={() => backToChat()} title="Back to the chat" />}
                  <PaneTitle>
                    Terminal {ptyIds.indexOf(id) + 1 || ""}
                    {ptyNodes[id] && <span className="font-normal text-muted-foreground"> · {ptyNodes[id]}</span>}
                  </PaneTitle>
                </>
              }
            >
              <WindowButtons narrow={narrow} maximized={full} onToggleMaximized={() => toggleFull(key)} esc="Esc outside a shell" />
              {onlineDevices.length === 0 ? (
                <PaneButton icon={PlusSignIcon} onClick={() => void addTerminal(undefined, key)} title="New terminal, under this one" />
              ) : (
                <DropdownMenu>
                  <DropdownMenuTrigger render={<PaneButton icon={PlusSignIcon} title="New terminal, under this one" />} />
                  <DropdownMenuContent align="end" className="w-48">
                    <DropdownMenuGroup>
                      <DropdownMenuLabel>New terminal</DropdownMenuLabel>
                      <DropdownMenuItem onClick={() => void addTerminal(undefined, key)}>On this server</DropdownMenuItem>
                      {onlineDevices.map((d) => (
                        <DropdownMenuItem key={d.id} onClick={() => void addTerminal(d.name, key)}>
                          On {d.name}
                        </DropdownMenuItem>
                      ))}
                    </DropdownMenuGroup>
                  </DropdownMenuContent>
                </DropdownMenu>
              )}
              <PaneButton icon={Cancel01Icon} onClick={() => void closeTerminal(id)} title="End this shell" />
            </PaneHead>
            {/* Terminal positions itself absolutely, so this has to be a
                positioning context or it escapes the pane. Hidden, it stays
                idle: a terminal only joins its channel once it has a size. */}
            <div className="relative min-h-0 flex-1">
              <Suspense fallback={null}>
                <Terminal sessionId={id} active={on} onClosed={() => dropTerminal(id)} />
              </Suspense>
            </div>
          </div>
        )
      }
    }
  }

  const sidebar = (
    <Sidebar
      sessions={sessions}
      activeId={activeId}
      renamingId={renaming}
      onRenamed={renamed}
      onSelect={select}
      onCreate={create}
      onDelete={remove}
      onMove={(id) => {
        setDrawerOpen(false)
        setMoving(id)
      }}
      onMoveTo={moveToDir}
      onRenameDirectory={moveDirectory}
      directoryOrder={directoryOrder}
      onOrderDirectories={orderDirectories}
      narrow={narrow}
      onSearch={() => openOver(setSearching)}
      canvasOpen={activeId !== null && canvasShown(activeId)}
      canvasFor={activeId}
      onToggleCanvas={() => {
        if (!activeId) return
        if (narrow) setDrawerOpen(false)
        toggleCanvas(activeId)
      }}
      terminalOpen={terminalsHere.length > 0 && (!narrow || topLeaf?.win.kind === "terminal")}
      terminalCount={ptyIds.length}
      onToggleTerminal={() => {
        if (narrow) setDrawerOpen(false)
        void toggleTerminal()
      }}
      browserOpen={isOn("browser")}
      onToggleBrowser={() => toggleOne({ kind: "browser" })}
      appsOpen={isOn("apps")}
      onToggleApps={() => toggleOne({ kind: "apps" })}
      onDevices={() => setDevicesOpen(true)}
      onSettings={() => setSettingsOpen(true)}
    />
  )

  return (
    // On a desktop the sidebar and the windows are cards on the sidebar's
    // colour; on a phone the sidebar is a drawer over the one window shown,
    // which has the whole screen. Its open states are kept here: see
    // `SidebarProvider`.
    <SidebarProvider
      open={!popped && sidebarOpen && !maximized && (!crowded || peek)}
      onOpenChange={(open) => {
        if (crowded) setPeek(open)
        else setSidebarOpen(open)
      }}
      openMobile={drawerOpen}
      onOpenMobileChange={setDrawerOpen}
      className={
        // `app` and `maximized` are for the title-bar rules in App.css.
        "app bg-sidebar font-sans text-foreground" + (maximized ? " maximized" : "")
      }
    >
      {!popped && sidebar}
      {/* Here rather than in the sidebar, which a phone's drawer unmounts
          while shut. */}
      <SettingsDialog
        open={settingsOpen}
        onOpenChange={setSettingsOpen}
        push={push}
      />
      <DevicesDialog
        open={devicesOpen}
        onOpenChange={setDevicesOpen}
        devices={devices}
        onUpsert={upsertDevice}
        onConnect={connectDevice}
        onTerminal={(d) => void deviceTerminal(d)}
      />

      {/* sidebar | desk. The target device is a foldable, so a narrow
          viewport is a tall one rather than a reason to restack: the sidebar
          collapses instead, and on a phone one window has the screen. */}
      <main className={"relative flex min-h-0 min-w-0 flex-1 sm:p-1" + (popped ? "" : " sm:pl-0")}>
        <Desk
          desk={desk}
          onDesk={setDesk}
          narrow={narrow}
          popped={popped !== null}
          onPopOut={(key, size) => popOut(key, size) && closeWin(key)}
          render={renderWin}
          onDrop={(drag, target, side) => void dropped(drag, target, side)}
          empty={
            <div className="flex flex-1 flex-col items-center justify-center gap-3 p-4 font-sans text-muted-foreground">
              <p>{sessions.length ? "Nothing open here. Drag a session in from the sidebar, or start one." : "No sessions yet."}</p>
              <div className="flex flex-wrap justify-center gap-2">
                {(["claude_code", "codex", "kiro", "antigravity"] as const).map((backend) => (
                  <Button key={backend} variant="outline" onClick={() => create(backend)}>
                    <BackendIcon backend={backend} />
                    New {BACKEND_NAMES[backend]} session
                  </Button>
                ))}
              </div>
            </div>
          }
        />
      </main>

      {searching && (
        <Search sessions={sessions} search={search} onOpen={select} onClose={() => setSearching(false)} />
      )}
      {moving && (
        <MovePicker
          title={`Move ${sessions.find((s) => s.id === moving)?.title ?? moving} to…`}
          dirs={filed(sessions, directoryOrder)}
          current={sessions.find((s) => s.id === moving)?.directory ?? ROOT}
          onPick={(dir) => moveToDir(moving, dir)}
          onClose={() => setMoving(null)}
        />
      )}
      {deleting && (
        <Confirm
          title={`Delete ${sessions.find((s) => s.id === deleting)?.title ?? deleting}?`}
          detail="The session and its whole history, with what it made. This cannot be undone."
          onYes={async () => {
            const id = deleting
            await deleteAgent(id)
            drop(id)
          }}
          onClose={() => setDeleting(null)}
        />
      )}
      <ViewportReadout />
    </SidebarProvider>
  )
}

const BACKEND_NAMES = {
  claude_code: "Claude Code",
  codex: "Codex",
  kiro: "Kiro",
  antigravity: "Antigravity",
} as const

export default App
