import { useSyncExternalStore, type DragEvent } from "react"
import type { CanvasItem } from "./canvasItems"
import type { Win } from "./desk"

/**
 * What is being dragged onto the desk: a window already on it (by its title
 * bar), or something to open in one — a session from the sidebar, a file
 * for the canvas, the browser, a terminal.
 *
 * Held here rather than in the drag's `dataTransfer`, which a page can read
 * only on drop: the desk has to know what is coming while it is still over
 * it, to show where it would go. The transfer carries a marker alone, as a
 * drag with nothing in it does not start in Firefox; the marker is also how
 * the chat's file drop knows to leave it alone.
 */
export type Drag =
  | { move: string }
  | { open: Win; item?: CanvasItem }
  // A terminal: one running that no window shows, or a new one.
  | { terminal: true }

export const DRAG_TYPE = "application/x-loom-window"

let held: Drag | null = null
const listeners = new Set<() => void>()
const set = (d: Drag | null) => {
  held = d
  listeners.forEach((f) => f())
}

export const dragged = () => held

/** The drag under way, if it is one of ours. */
export function useDragging(): Drag | null {
  return useSyncExternalStore(
    (f) => {
      listeners.add(f)
      return () => listeners.delete(f)
    },
    () => held,
  )
}

/**
 * Props that make an element a drag source for `what`. `what` is read when
 * the drag starts, so a source can work out what it carries then.
 */
export function dragSource(what: () => Drag | null) {
  return {
    draggable: true,
    onDragStart: (e: DragEvent) => {
      const d = what()
      if (!d) {
        e.preventDefault()
        return
      }
      e.stopPropagation()
      e.dataTransfer.setData(DRAG_TYPE, "1")
      e.dataTransfer.effectAllowed = "move"
      // After the browser has taken its picture of what is dragged: the desk
      // putting its overlay up in the same frame can cancel the drag in Chrome.
      requestAnimationFrame(() => set(d))
    },
    onDragEnd: () => set(null),
  }
}

/** Over or onto the desk, the drag done with. */
export const endDrag = () => set(null)
