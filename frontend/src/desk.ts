import { useEffect, useState } from "react"

/**
 * The desktop's windows: a tree of rows and columns, AeroSpace's (and i3's)
 * shape. A leaf is one window; a split lays its children out side by side
 * (`row`) or one above another (`col`), each taking its share of the split.
 * Nothing floats, so nothing is ever under anything else.
 *
 * A window is named by what it shows (`keyOf`), and that name is also its id:
 * each thing is on the desk at most once, across every workspace. A
 * conversation or a terminal is a channel, and Phoenix lets one socket join a
 * topic once — a second window on it would push the first off.
 *
 * Workspaces are layouts of their own, one shown at a time. All of it is this
 * browser's: a phone and a 32-inch screen want different layouts, so nothing
 * here goes to the server.
 */

export type Win =
  | { kind: "chat"; session: string }
  | { kind: "canvas"; session: string }
  | { kind: "terminal"; pty: string }
  | { kind: "browser" }
  | { kind: "apps" }
  | { kind: "desktop"; device: string }

export type Leaf = { id: string; win: Win }
export type Split = { id: string; dir: "row" | "col"; kids: Node[]; sizes: number[] }
export type Node = Leaf | Split

export type Space = {
  id: string
  name: string
  root: Node | null
  // The window last clicked into, and the ones before it, newest first: where
  // a session picked in the sidebar goes, and who has the screen on a phone.
  recent: string[]
  // A window given the whole desk, the others hidden behind it.
  full: string | null
}

export type Desk = { spaces: Space[]; current: string }

// Where on a window something is dropped: beside it on one side, or in its
// place.
export type Side = "left" | "right" | "top" | "bottom" | "center"

export type Rect = { x: number; y: number; w: number; h: number }

export const isLeaf = (n: Node): n is Leaf => "win" in n

export function keyOf(win: Win): string {
  switch (win.kind) {
    case "chat":
    case "canvas":
      return `${win.kind}:${win.session}`
    case "terminal":
      return `terminal:${win.pty}`
    case "desktop":
      return `desktop:${win.device}`
    default:
      return win.kind
  }
}

/** The window a key names; null for one this version doesn't know. */
export function winOf(key: string): Win | null {
  const [kind, ...rest] = key.split(":")
  const id = rest.join(":")
  switch (kind) {
    case "chat":
    case "canvas":
      return id ? { kind, session: id } : null
    case "terminal":
      return id ? { kind, pty: id } : null
    case "desktop":
      return id ? { kind, device: id } : null
    case "browser":
    case "apps":
      return id ? null : { kind }
    default:
      return null
  }
}

const newId = () => Math.random().toString(36).slice(2, 10)

export function leaves(n: Node | null): Leaf[] {
  if (!n) return []
  return isLeaf(n) ? [n] : n.kids.flatMap(leaves)
}

/** The workspace holding window `key`, if any does. */
export function spaceOf(desk: Desk, key: string): Space | null {
  return desk.spaces.find((s) => leaves(s.root).some((l) => l.id === key)) ?? null
}

export function current(desk: Desk): Space {
  return desk.spaces.find((s) => s.id === desk.current) ?? desk.spaces[0]
}

/** The window that has the keyboard: the last one clicked into, else the first. */
export function focused(space: Space): string | null {
  const ids = new Set(leaves(space.root).map((l) => l.id))
  return space.recent.find((k) => ids.has(k)) ?? leaves(space.root)[0]?.id ?? null
}

// ── Tree surgery ────────────────────────────────────────────────────────────

const dirOf = (side: Side): "row" | "col" => (side === "left" || side === "right" ? "row" : "col")
const before = (side: Side) => side === "left" || side === "top"

/**
 * One child for a split of one, and a split inside one going the same way
 * merged into it, its share divided among its children: so moving windows
 * about never leaves a tree deeper than what is on screen.
 */
function tidy(n: Node | null): Node | null {
  if (!n || isLeaf(n)) return n
  const kids: Node[] = []
  const sizes: number[] = []
  n.kids.forEach((k, i) => {
    const t = tidy(k)
    if (!t) return
    if (!isLeaf(t) && t.dir === n.dir) {
      t.kids.forEach((kk, j) => {
        kids.push(kk)
        sizes.push(n.sizes[i] * t.sizes[j])
      })
    } else {
      kids.push(t)
      sizes.push(n.sizes[i])
    }
  })
  if (kids.length === 0) return null
  if (kids.length === 1) return kids[0]
  const total = sizes.reduce((a, b) => a + b, 0)
  return { ...n, kids, sizes: sizes.map((s) => s / total) }
}

/** The tree without window `key`; its share goes to its neighbours. */
export function remove(n: Node | null, key: string): Node | null {
  const cut = (n: Node): Node | null => {
    if (isLeaf(n)) return n.id === key ? null : n
    const kept = n.kids.map(cut)
    return { ...n, kids: kept.filter((k): k is Node => k !== null), sizes: n.sizes.filter((_, i) => kept[i] !== null) }
  }
  return n ? tidy(cut(n)) : null
}

/**
 * `win` put in beside window `target` on `side`, or in its place
 * (`center`). With no target, beside everything: along an edge of the desk,
 * a share as big as the others'.
 *
 * How much room it gets beside a window, `room`:
 *  - `half`: half of that window's. A drop is aimed — the preview showed
 *    that half — so it gets what was shown.
 *  - `share`: one more share of the split it joins, the others giving up
 *    room in proportion, so how they were sized against each other stays.
 *    For a window opened by a click, nobody aimed at anything: two at 50:50
 *    become three at a third, not 25:25:50.
 */
export type Room = "half" | "share"

export function insert(n: Node | null, target: string | null, side: Side, win: Win, room: Room = "share"): Node {
  const leaf: Leaf = { id: keyOf(win), win }
  if (!n) return leaf
  if (target === null) {
    const dir = dirOf(side)
    if (!isLeaf(n) && n.dir === dir) {
      const share = 1 / (n.kids.length + 1)
      const sizes = n.sizes.map((s) => s * (1 - share))
      return before(side)
        ? { ...n, kids: [leaf, ...n.kids], sizes: [share, ...sizes] }
        : { ...n, kids: [...n.kids, leaf], sizes: [...sizes, share] }
    }
    return tidy({
      id: newId(),
      dir,
      kids: before(side) ? [leaf, n] : [n, leaf],
      sizes: [0.5, 0.5],
    })!
  }

  const put = (n: Node): Node => {
    if (isLeaf(n)) {
      if (n.id !== target) return n
      if (side === "center") return leaf
      return { id: newId(), dir: dirOf(side), kids: before(side) ? [leaf, n] : [n, leaf], sizes: [0.5, 0.5] }
    }
    // Beside a child of a split going the same way: one more child of it,
    // rather than a split of two inside.
    const i = n.kids.findIndex((k) => isLeaf(k) && k.id === target)
    if (i >= 0 && side !== "center" && n.dir === dirOf(side)) {
      const at = before(side) ? i : i + 1
      const kids = [...n.kids]
      kids.splice(at, 0, leaf)
      let sizes: number[]
      if (room === "half") {
        const half = n.sizes[i] / 2
        sizes = [...n.sizes]
        sizes[i] = half
        sizes.splice(at, 0, half)
      } else {
        const share = 1 / (n.kids.length + 1)
        sizes = n.sizes.map((s) => s * (1 - share))
        sizes.splice(at, 0, share)
      }
      return { ...n, kids, sizes }
    }
    return { ...n, kids: n.kids.map(put) }
  }
  return tidy(put(n))!
}

/** Two windows trading places. */
export function swap(n: Node | null, a: string, b: string): Node | null {
  const all = leaves(n)
  const wa = all.find((l) => l.id === a)
  const wb = all.find((l) => l.id === b)
  if (!n || !wa || !wb) return n
  const go = (n: Node): Node =>
    isLeaf(n) ? (n.id === a ? wb : n.id === b ? wa : n) : { ...n, kids: n.kids.map(go) }
  return go(n)
}

export function resize(n: Node | null, split: string, sizes: number[]): Node | null {
  const go = (n: Node): Node =>
    isLeaf(n) ? n : n.id === split ? { ...n, sizes } : { ...n, kids: n.kids.map(go) }
  return n ? go(n) : null
}

// ── Geometry ────────────────────────────────────────────────────────────────

/** A boundary between two children of a split, to drag. */
export type Seam = { split: string; index: number; dir: "row" | "col"; at: Rect; within: Rect; sizes: number[] }

/** Each window's place on the desk, and the seams between them, as fractions of it. */
export function layout(n: Node | null): { rects: Map<string, Rect>; seams: Seam[] } {
  const rects = new Map<string, Rect>()
  const seams: Seam[] = []
  const go = (n: Node, r: Rect) => {
    if (isLeaf(n)) {
      rects.set(n.id, r)
      return
    }
    let offset = 0
    n.kids.forEach((k, i) => {
      const s = n.sizes[i]
      const kr =
        n.dir === "row"
          ? { x: r.x + r.w * offset, y: r.y, w: r.w * s, h: r.h }
          : { x: r.x, y: r.y + r.h * offset, w: r.w, h: r.h * s }
      go(k, kr)
      offset += s
      if (i < n.kids.length - 1) {
        const at =
          n.dir === "row" ? { x: r.x + r.w * offset, y: r.y, w: 0, h: r.h } : { x: r.x, y: r.y + r.h * offset, w: r.w, h: 0 }
        seams.push({ split: n.id, index: i, dir: n.dir, at, within: r, sizes: n.sizes })
      }
    })
  }
  if (n) go(n, { x: 0, y: 0, w: 1, h: 1 })
  return { rects, seams }
}

// ── Whole-desk changes ──────────────────────────────────────────────────────

const withSpace = (desk: Desk, id: string, f: (s: Space) => Space): Desk => ({
  ...desk,
  spaces: desk.spaces.map((s) => (s.id === id ? f(s) : s)),
})

const touch = (s: Space, key: string): Space => ({ ...s, recent: [key, ...s.recent.filter((k) => k !== key)].slice(0, 20) })

/** Window `key` clicked into: it has the keyboard, and its workspace is shown. */
export function focus(desk: Desk, key: string): Desk {
  const space = spaceOf(desk, key)
  if (!space) return desk
  return withSpace({ ...desk, current: space.id }, space.id, (s) => ({
    ...touch(s, key),
    full: s.full && s.full !== key ? null : s.full,
  }))
}

/** Window `key` off the desk, wherever it is. */
export function close(desk: Desk, key: string): Desk {
  return {
    ...desk,
    spaces: desk.spaces.map((s) => ({
      ...s,
      root: remove(s.root, key),
      full: s.full === key ? null : s.full,
    })),
  }
}

/**
 * `win` on the current workspace beside `target` (or the desk's edge), taken
 * from wherever it was; or traded with `target` when dropped on it. Shown and
 * focused either way.
 */
export function place(desk: Desk, win: Win, target: string | null, side: Side, room: Room = "share"): Desk {
  const key = keyOf(win)
  if (key === target) return focus(desk, key)
  const here = current(desk)
  const inHere = leaves(here.root).some((l) => l.id === key)
  if (side === "center" && target && inHere) {
    return focus(withSpace(desk, here.id, (s) => ({ ...s, root: swap(s.root, key, target), full: null })), key)
  }
  const off = close(desk, key)
  return focus(
    withSpace(off, here.id, (s) => {
      // Dropped on a window that went with it (a split of one): beside the rest.
      const t = target && leaves(s.root).some((l) => l.id === target) ? target : null
      const replaced = side === "center" && t ? t : null
      return {
        ...s,
        root: insert(s.root, t, t ? side : side === "center" ? "right" : side, win, room),
        recent: replaced ? s.recent.filter((k) => k !== replaced) : s.recent,
        full: null,
      }
    }),
    key,
  )
}

export const setFull = (desk: Desk, key: string | null): Desk =>
  withSpace(desk, current(desk).id, (s) => ({ ...s, full: key }))

export const resizeIn = (desk: Desk, split: string, sizes: number[]): Desk =>
  withSpace(desk, current(desk).id, (s) => ({ ...s, root: resize(s.root, split, sizes) }))

/** Every window `keep` turns down taken off, wherever it is. */
export function prune(desk: Desk, keep: (win: Win) => boolean): Desk {
  const gone = desk.spaces.flatMap((s) => leaves(s.root)).filter((l) => !keep(l.win))
  return gone.reduce((d, l) => close(d, l.id), desk)
}

// ── Kept in this browser ────────────────────────────────────────────────────

const KEY = "loom_desk"

function load(): Desk {
  try {
    const desk = JSON.parse(localStorage.getItem(KEY) ?? "null") as Desk | null
    // One workspace for now, with nowhere to switch to another: a desk saved
    // with several keeps the one that was shown. The windows of the others
    // close; their sessions and shells go on.
    if (desk?.spaces?.length) return { spaces: [current(desk)], current: current(desk).id }
  } catch {
    // A desk this version cannot read starts over.
  }
  const id = newId()
  return { spaces: [{ id, name: "1", root: null, recent: [], full: null }], current: id }
}

/**
 * This browser's desk; or, given `only` (a window popped out into one of its
 * own), a desk of that window alone, kept nowhere: the layout saved is the
 * main window's.
 */
export function useDesk(only: Win | null = null) {
  const [desk, setDesk] = useState(() => {
    if (!only) return load()
    const id = newId()
    const key = keyOf(only)
    return { spaces: [{ id, name: "1", root: { id: key, win: only }, recent: [key], full: null }], current: id }
  })
  useEffect(() => {
    if (!only) localStorage.setItem(KEY, JSON.stringify(desk))
  }, [desk])
  return [desk, setDesk] as const
}
