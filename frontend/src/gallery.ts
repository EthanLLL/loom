import type { TreeFile } from "./api"
import { itemForAttachment, itemForPath, viewerFor, type CanvasItem } from "./canvasItems"

/**
 * A session's files as an album (Gallery.tsx), as the iOS app shows them:
 * uploads and outputs together, newest first; a directory under `output/`
 * with an `index.html` is one item, the page; the directories at the top
 * are folders, each holding everything under it in one grid, one level and
 * no deeper. Its card's cover and count come from the summary's `media`
 * (`Loom.Agent.Media`), counted the same way.
 */
export type GalleryItem = {
  session: string
  source: "output" | "files"
  // A page's is its directory's.
  path: string
  mtime: number
  size: number
  page: boolean
}

export type GalleryFolder = { name: string; items: GalleryItem[] }

export type Album = { items: GalleryItem[]; folders: GalleryFolder[] }

const newer = (a: { mtime: number; name: string }, b: { mtime: number; name: string }) =>
  b.mtime - a.mtime || a.name.localeCompare(b.name)

export const itemName = (item: GalleryItem) => item.path.split("/").pop() ?? item.path

export function buildAlbum(session: string, tree: { files: TreeFile[]; output: TreeFile[] }): Album {
  const all: GalleryItem[] = tree.files.map((f) => ({ session, source: "files", path: f.path, mtime: f.mtime, size: f.size, page: false }))
  // Directories with a page of their own; `output/index.html` is a file.
  const pages = new Set(
    tree.output.filter((f) => f.path.endsWith("/index.html")).map((f) => f.path.slice(0, -"/index.html".length)),
  )
  const grouped = new Map<string, { mtime: number; size: number }>()
  for (const f of tree.output) {
    const parts = f.path.split("/")
    let page: string | null = null
    for (let i = 1; i < parts.length; i++) {
      const dir = parts.slice(0, i).join("/")
      if (pages.has(dir)) {
        page = dir
        break
      }
    }
    if (page === null) {
      all.push({ session, source: "output", path: f.path, mtime: f.mtime, size: f.size, page: false })
    } else {
      const had = grouped.get(page) ?? { mtime: 0, size: 0 }
      grouped.set(page, { mtime: Math.max(had.mtime, f.mtime), size: had.size + f.size })
    }
  }
  for (const [path, { mtime, size }] of grouped) all.push({ session, source: "output", path, mtime, size, page: true })
  all.sort((a, b) => newer({ mtime: a.mtime, name: itemName(a) }, { mtime: b.mtime, name: itemName(b) }))

  const items: GalleryItem[] = []
  const folders = new Map<string, GalleryItem[]>()
  for (const item of all) {
    const slash = item.path.indexOf("/")
    if (slash < 0) items.push(item)
    else {
      const name = item.path.slice(0, slash)
      folders.set(name, [...(folders.get(name) ?? []), item])
    }
  }
  return {
    items,
    folders: [...folders]
      .map(([name, items]) => ({ name, items }))
      .sort((a, b) => newer({ mtime: a.items[0]?.mtime ?? 0, name: a.name }, { mtime: b.items[0]?.mtime ?? 0, name: b.name })),
  }
}

/** A picture of itself in the grid: an image, or a video's first frame. */
export function pictured(path: string): "image" | "video" | null {
  const viewer = viewerFor(path)
  return viewer === "image" || viewer === "video" ? viewer : null
}

export const coverOf = (items: GalleryItem[]) => items.find((i) => !i.page && pictured(i.path))

/** What the canvas shows for it, or null when it can only be downloaded. */
export function canvasItemFor(item: GalleryItem): CanvasItem | null {
  const shown: CanvasItem | null = item.page
    ? { path: `${item.path}/index.html`, title: item.path, download: { kind: "dir", path: item.path } }
    : item.source === "files"
      ? itemForAttachment({ name: itemName(item), path: item.path, size: item.size, content_type: "" })
      : itemForPath(item.path)
  return shown && { ...shown, session: item.session }
}
