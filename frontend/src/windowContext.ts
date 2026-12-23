import { createContext, useContext } from "react"
import type { dragSource } from "./drag"

/**
 * What a window on the desk tells the bar at its top (`PaneHead`, the chat's
 * header): where it sits, so the bars along the top line up with the
 * sidebar's and those at the window's corners clear the title bar's buttons;
 * and how to drag it by the bar. Outside the desk (the iOS app)
 * there is none, and the bars are as they were.
 */
export type WindowPlace = {
  id: string
  top: boolean
  left: boolean
  // The only window on the workspace, or on a phone: nothing to make room
  // for, nothing to close it beside.
  alone: boolean
  drag: ReturnType<typeof dragSource> | null
  // Into a browser window of its own; null where it can't be (a phone, the
  // chat, a window already on its own).
  popOut: (() => void) | null
  // The window popped out, alone in a browser window: nothing to fill.
  popped: boolean
}

export const WindowContext = createContext<WindowPlace | null>(null)

export const useWindow = () => useContext(WindowContext)
