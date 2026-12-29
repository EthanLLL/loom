import { lazy, Suspense, useEffect, useState } from "react"
import { touches, type CanvasItem } from "../canvasItems"
import { Canvas } from "../Canvas"
import { obj, str, useNativeAction, usePost } from "../native"
import { setThemePref, type ThemePref } from "../theme"
import { useNarrow } from "../useNarrow"

const Browser = lazy(() => import("../Browser").then((m) => ({ default: m.Browser })))

const CANVAS_KEY = "loom_canvas"

function loadCanvases(): Record<string, CanvasItem> {
  try {
    return JSON.parse(localStorage.getItem(CANVAS_KEY) ?? "{}")
  } catch {
    return {}
  }
}

/**
 * The iOS app's one web view (`?surface=pane`, native.ts): what its right-hand
 * column shows under the glass bar — the canvas or Loom's browser. The bar's
 * buttons are the app's; they reach the pane as actions (see Canvas.tsx and
 * Browser.tsx), and the pane says what the bar should show. What each
 * session's canvas shows is kept as App.tsx keeps it, under the same key, so
 * a browser on the same device agrees. The files are the app's own: it opens
 * one here with `canvas-open`, and the canvas shows the session of the file
 * last opened, whichever the conversation is on.
 */
export function NativePane() {
  const [pane, setPane] = useState<"canvas" | "browser" | null>(null)
  const [sessionId, setSessionId] = useState<string | null>(null)
  const [canvases, setCanvases] = useState(loadCanvases)
  const [filesRev, setFilesRev] = useState(0)
  const narrow = useNarrow()

  useEffect(() => localStorage.setItem(CANVAS_KEY, JSON.stringify(canvases)), [canvases])

  // Chosen in the app's own Settings; this page's copy of it is in the same
  // storage, but read only on load.
  useNativeAction("settings-theme", (value) => setThemePref(str(value) as ThemePref))

  useNativeAction("show", (value) => {
    const { pane: p, session } = obj(value)
    setPane(p === "canvas" || p === "browser" ? p : null)
    // The conversation's session, until a file of another is opened.
    if (str(session) !== "") setSessionId((current) => current ?? str(session))
  })

  const open = (session: string, item: CanvasItem) => {
    setSessionId(session)
    setCanvases((all) => ({ ...all, [session]: { ...item, rev: Date.now() } }))
  }
  // A file opened in the app, a link tapped, or a turn that built a page.
  useNativeAction("canvas-open", (value) => {
    const { session, item } = obj(value)
    if (str(session) !== "") open(str(session), item as CanvasItem)
  })
  // A turn rewrote what the canvas shows, or brought new files.
  useNativeAction("canvas-files", (value) => {
    const { session, outputs } = obj(value)
    const changed = Array.isArray(outputs) ? outputs.map(str) : []
    if (str(session) === sessionId) setFilesRev((n) => n + 1)
    setCanvases((all) => {
      const item = all[str(session)]
      return item && touches(item, changed) ? { ...all, [str(session)]: { ...item, rev: Date.now() } } : all
    })
  })

  // Up, after the listeners above: the app holds its actions until this, as
  // a reload loses them.
  usePost({ ready: true })

  const shown = sessionId ? canvases[sessionId] : undefined

  return (
    <div className="flex h-dvh min-h-0 flex-col bg-background font-sans text-foreground">
      {pane === "canvas" && (
        <Canvas
          sessionId={sessionId}
          item={shown ?? null}
          filesRev={filesRev}
          onOpen={(item) => sessionId && open(sessionId, item)}
          narrow={narrow}
          onBack={() => {}}
          maximized={false}
          onToggleMaximized={() => {}}
          tree={false}
        />
      )}
      {pane === "browser" && (
        <Suspense fallback={null}>
          <Browser narrow={narrow} maximized={false} onToggleMaximized={() => {}} onClose={() => {}} />
        </Suspense>
      )}
    </div>
  )
}
