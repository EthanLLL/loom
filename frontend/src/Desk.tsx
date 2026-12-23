import { useRef, useState, type CSSProperties, type DragEvent, type ReactNode } from "react"
import { cn } from "cn"
import {
  current,
  focus,
  focused,
  layout,
  leaves,
  resizeIn,
  type Desk as DeskState,
  type Leaf,
  type Rect,
  type Seam,
  type Side,
} from "./desk"
import { dragSource, endDrag, useDragging, type Drag } from "./drag"
import { WindowContext, type WindowPlace } from "./windowContext"

// How near the desk's own edge a drop goes beside everything rather than
// beside the window there, in pixels; and how far into a window from its
// edge a drop is still beside it rather than in its place, as a share of it.
const EDGE = 24
const SIDE_ZONE = 0.3
// The least a window can be squeezed to by a seam, in pixels.
const MIN = 180

type Spot = { target: string | null; side: Side; preview: Rect }

/**
 * The desk: the windows of every workspace, each a card, and the bar of
 * workspaces under them.
 *
 * Every window is drawn in one flat layer, placed where the layout puts it,
 * whichever workspace it is on — those of the others are hidden, not
 * unmounted. So moving one, or switching workspaces, only changes where it
 * is drawn: a terminal keeps its scrollback, a page its state, a
 * conversation its channel.
 *
 * Dragging goes over an overlay laid over all of it, as a page or a remote
 * screen in an iframe would swallow the drag events otherwise. Where it would
 * land is worked out from the pointer and the layout, and shown before it
 * does.
 */
export function Desk({
  desk,
  onDesk,
  narrow,
  render,
  onDrop,
  empty,
  popped,
  onPopOut,
}: {
  desk: DeskState
  onDesk: (f: (d: DeskState) => DeskState) => void
  narrow: boolean
  render: (leaf: Leaf, visible: boolean) => ReactNode
  onDrop: (drag: Drag, target: string | null, side: Side) => void
  empty: ReactNode
  // This page is one window popped out of the desk.
  popped: boolean
  onPopOut: (key: string, size: { width: number; height: number }) => void
}) {
  const here = current(desk)
  const { rects, seams } = layout(here.root)
  const shown = leaves(here.root)
  const top = focused(here)
  // On a phone, only the window last used; one maximized, only that.
  const solo = narrow ? top : here.full && shown.some((l) => l.id === here.full) ? here.full : null
  const dragging = useDragging()
  const box = useRef<HTMLDivElement>(null)
  const [spot, setSpot] = useState<Spot | null>(null)
  const [resizing, setResizing] = useState<"row" | "col" | null>(null)

  const whole: Rect = { x: 0, y: 0, w: 1, h: 1 }
  const rectOf = (id: string) => (solo ? (id === solo ? whole : null) : (rects.get(id) ?? null))

  // Where a drop at the pointer would go.
  const spotAt = (e: DragEvent): Spot | null => {
    const el = box.current
    if (!el || !dragging) return null
    const b = el.getBoundingClientRect()
    const px = e.clientX - b.left
    const py = e.clientY - b.top
    const fx = px / b.width
    const fy = py / b.height
    if (shown.length === 0) return { target: null, side: "right", preview: whole }

    const edges: [Side, number][] = [
      ["left", px],
      ["right", b.width - px],
      ["top", py],
      ["bottom", b.height - py],
    ]
    const [edge, gap] = edges.reduce((a, c) => (c[1] < a[1] ? c : a))
    if (!solo && gap < EDGE) return { target: null, side: edge, preview: band(whole, edge, 0.3) }

    const id = solo ?? shown.find((l) => inside(rects.get(l.id)!, fx, fy))?.id
    if (!id) return null
    const r = rectOf(id)!
    const lx = (fx - r.x) / r.w
    const ly = (fy - r.y) / r.h
    const sides: [Side, number][] = [
      ["left", lx],
      ["right", 1 - lx],
      ["top", ly],
      ["bottom", 1 - ly],
    ]
    const [near, d] = sides.reduce((a, c) => (c[1] < a[1] ? c : a))
    const side: Side = d > SIDE_ZONE ? "center" : near
    if ("move" in dragging && dragging.move === id) return null
    return { target: id, side, preview: side === "center" ? r : band(r, side, 0.5) }
  }

  const place = (r: Rect | null): CSSProperties =>
    r ? { left: pct(r.x), top: pct(r.y), width: pct(r.w), height: pct(r.h) } : { display: "none" }

  return (
    <div className="flex min-h-0 min-w-0 flex-1 flex-col">
      <div ref={box} className="relative min-h-0 flex-1">
        {desk.spaces.flatMap((space) =>
          leaves(space.root).map((leaf) => {
            const r = space.id === here.id ? rectOf(leaf.id) : null
            const ctx: WindowPlace = {
              id: leaf.id,
              top: !!r && r.y < 0.001,
              left: !!r && r.x < 0.001,
              // Maximized is not alone: the others are behind it, and its
              // button to give them back has to stay.
              alone: narrow || shown.length === 1,
              drag: narrow ? null : dragSource(() => ({ move: leaf.id })),
              popOut:
                narrow || popped || leaf.win.kind === "chat"
                  ? null
                  : () => {
                      const b = box.current?.getBoundingClientRect()
                      const rr = rectOf(leaf.id)
                      onPopOut(leaf.id, { width: (b?.width ?? 0) * (rr?.w ?? 0), height: (b?.height ?? 0) * (rr?.h ?? 0) })
                    },
              popped,
            }
            const chat = leaf.win.kind === "chat"
            return (
              <div
                key={leaf.id}
                // `win-*` are for the title-bar rules in App.css: the bars at
                // the desk's top corners keep clear of the window's buttons.
                className={cn(
                  "absolute flex min-h-0 min-w-0 sm:p-1",
                  r && r.y < 0.001 && "win-top",
                  r && r.x < 0.001 && "win-left",
                  r && r.x + r.w > 0.999 && "win-right",
                )}
                style={place(r)}
                // Clicking into a window gives it the keyboard; capture, so a
                // click a page or a shell keeps for itself still counts.
                onPointerDownCapture={() => top !== leaf.id && onDesk((d) => focus(d, leaf.id))}
              >
                <div
                  className={cn(
                    "flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden" + CARD,
                    !chat &&
                      "sm:pointer-coarse:pb-3 max-sm:pt-[env(safe-area-inset-top)] max-sm:pb-[env(safe-area-inset-bottom)]",
                    // Which window has the keyboard, when there are several to tell apart.
                    !ctx.alone && !solo && top === leaf.id && "sm:ring-ring/50",
                  )}
                >
                  <WindowContext.Provider value={ctx}>{render(leaf, !!r)}</WindowContext.Provider>
                </div>
              </div>
            )
          }),
        )}

        {shown.length === 0 && <div className="absolute inset-0 flex sm:p-1"><div className={"flex flex-1" + CARD}>{empty}</div></div>}

        {!solo &&
          seams.map((s) => (
            <SeamHandle
              key={`${s.split}:${s.index}`}
              seam={s}
              box={box}
              onSizes={(sizes) => onDesk((d) => resizeIn(d, s.split, sizes))}
              onResizing={setResizing}
            />
          ))}

        {/* Over everything while a window is dragged or a seam is: an
            iframe under the pointer would take the events. */}
        {(dragging || resizing) && (
          <div
            className={cn(
              "absolute inset-0 z-40",
              resizing === "row" && "cursor-col-resize",
              resizing === "col" && "cursor-row-resize",
            )}
            // A seam's drag owns the pointer while it lasts, so a press here
            // means it ended unnoticed: let go of it rather than stay in the way.
            onPointerDown={() => !dragging && setResizing(null)}
            onDragOver={(e) => {
              const s = spotAt(e)
              if (!s) {
                setSpot(null)
                return
              }
              e.preventDefault()
              e.dataTransfer.dropEffect = "move"
              setSpot((old) => (same(old, s) ? old : s))
            }}
            onDragLeave={(e) => {
              if (!box.current?.contains(e.relatedTarget as Node | null)) setSpot(null)
            }}
            onDrop={(e) => {
              e.preventDefault()
              const s = spotAt(e)
              if (s && dragging) onDrop(dragging, s.target, s.side)
              setSpot(null)
              endDrag()
            }}
          >
            {spot && (
              <div
                className="pointer-events-none absolute p-1 transition-all duration-100"
                style={place(spot.preview)}
              >
                <div className="size-full rounded-xl border-2 border-primary bg-primary/15" />
              </div>
            )}
          </div>
        )}
      </div>

    </div>
  )
}

/** The boundary between two windows, dragged to share the room differently. */
function SeamHandle({
  seam,
  box,
  onSizes,
  onResizing,
}: {
  seam: Seam
  box: React.RefObject<HTMLDivElement | null>
  onSizes: (sizes: number[]) => void
  onResizing: (dir: "row" | "col" | null) => void
}) {
  const row = seam.dir === "row"
  const { at, within, sizes, index } = seam
  const style: CSSProperties = row
    ? { left: `calc(${pct(at.x)} - 4px)`, top: pct(at.y), width: 8, height: pct(at.h) }
    : { top: `calc(${pct(at.y)} - 4px)`, left: pct(at.x), height: 8, width: pct(at.w) }

  // The two windows either side, and how much of the split they share.
  const before = sizes.slice(0, index).reduce((a, b) => a + b, 0)
  const pair = sizes[index] + sizes[index + 1]
  const set = (a: number) => {
    const next = [...sizes]
    next[index] = a
    next[index + 1] = pair - a
    onSizes(next)
  }

  return (
    <div
      className={cn(
        "absolute z-30 touch-none hover:bg-primary/30 active:bg-primary/40",
        row ? "cursor-col-resize" : "cursor-row-resize",
      )}
      style={style}
      title="Drag to resize; double-click to make the two even"
      onDoubleClick={() => set(pair / 2)}
      onPointerDown={(e) => {
        const el = box.current
        if (!el || e.button !== 0) return
        e.preventDefault()
        const handle = e.currentTarget
        handle.setPointerCapture(e.pointerId)
        const b = el.getBoundingClientRect()
        const span = row ? within.w * b.width : within.h * b.height
        const min = Math.min(MIN / span, pair / 2)
        onResizing(seam.dir)
        const move = (ev: PointerEvent) => {
          const f = row
            ? ((ev.clientX - b.left) / b.width - within.x) / within.w
            : ((ev.clientY - b.top) / b.height - within.y) / within.h
          set(Math.min(pair - min, Math.max(min, f - before)))
        }
        // Ended by losing the capture, which follows a pointerup or a
        // pointercancel and also comes on its own: the button let go outside
        // the page, the window losing focus mid-drag. Waiting for pointerup
        // alone left the overlay up, and everything under it unclickable.
        const done = () => {
          handle.removeEventListener("pointermove", move)
          handle.removeEventListener("lostpointercapture", done)
          window.removeEventListener("blur", done)
          onResizing(null)
        }
        handle.addEventListener("pointermove", move)
        handle.addEventListener("lostpointercapture", done)
        window.addEventListener("blur", done)
      }}
    />
  )
}

const pct = (f: number) => `${f * 100}%`

const inside = (r: Rect, x: number, y: number) => x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h

function band(r: Rect, side: Side, share: number): Rect {
  switch (side) {
    case "left":
      return { ...r, w: r.w * share }
    case "right":
      return { ...r, x: r.x + r.w * (1 - share), w: r.w * share }
    case "top":
      return { ...r, h: r.h * share }
    case "bottom":
      return { ...r, y: r.y + r.h * (1 - share), h: r.h * share }
    default:
      return r
  }
}

const same = (a: Spot | null, b: Spot) => !!a && a.target === b.target && a.side === b.side

// Each window a card on the sidebar's colour, as shadcn's inset layout has
// its content; not on a phone, where the one shown has the screen. Their
// corners stay a card's even on a touch screen: only the sidebar's outer side
// follows the display's round corners (ui/sidebar.tsx), as rounder cards read
// as too soft.
export const CARD =
  " bg-background sm:overflow-hidden sm:rounded-xl sm:shadow-sm sm:ring-1 sm:ring-sidebar-border"
