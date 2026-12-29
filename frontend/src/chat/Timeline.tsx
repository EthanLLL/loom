import { ArrowDown02Icon } from "@hugeicons/core-free-icons"
import { HugeiconsIcon } from "@hugeicons/react"
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react"
import { Button } from "@/components/ui/button"
import type { TimelineItem } from "../agent"
import { Item } from "./Items"

// How many items are rendered at first, and added each time the reader nears
// the top. A join brings up to 500 events; on a phone, laying all of them out
// before the newest one shows is the slow part of opening it. Past those, the
// next page is fetched from the server (`loadEarlier`).
const PAGE = 60
// How close to the top counts as nearing it, in pixels.
const NEAR_TOP = 600

/**
 * The conversation, scrolled to the end and following it while the reader is
 * there. Scrolling up to read something while the agent streams must not yank
 * them back down.
 */
export function Timeline({
  items,
  earlier,
  loadEarlier,
  fillGap,
  target,
}: {
  items: TimelineItem[]
  // More history on the server, before the first item.
  earlier: boolean
  loadEarlier: () => Promise<void>
  fillGap: (fromBelow: boolean) => Promise<void>
  // A message to bring into view and mark, once per `at`.
  target: { key: string; at: number } | null
}) {
  const ref = useRef<HTMLDivElement>(null)
  const pinnedRef = useRef(true)
  // The ref decides whether to follow; this only drives the button, so a
  // scroll that does not cross the line re-renders nothing.
  const [pinned, setPinned] = useState(true)
  // More than a screen from the end, when the button shows: nearer, the end
  // is a flick away, and the bounce there does not make it flicker.
  const [far, setFar] = useState(false)
  // Set while `toBottom` scrolls. A smooth scroll fires scroll events all the
  // way down, and judging those by position would unpin it again — and bring
  // the button straight back — before it lands.
  const jumpingRef = useRef(false)
  // Where rendering starts once the reader has gone up, as a seq; until
  // then, the last PAGE. A seq rather than a count, so items fetched into a
  // gap below it, or earlier ones above, leave what is on screen where it is;
  // and not a key, which changes when a page lands next to a folded stretch.
  const [top, setTop] = useState<number | null>(null)
  // The scroll height before more was rendered above, and what was first
  // then, so the reader stays on the line they were reading instead of
  // jumping with the new content once something lands above it.
  const growFromRef = useRef<{ height: number; first: string | undefined } | null>(null)
  // Set while a page of earlier history is on its way, to render it on arrival.
  const revealRef = useRef(false)
  // The item `top` falls in: a stretch that a page has just grown upwards
  // still counts from where it now starts.
  const held = top === null ? -1 : Math.max(0, items.findLastIndex((item) => seqOf(item) <= top))
  const hidden = top !== null ? held : Math.max(0, items.length - PAGE)
  const visible = hidden > 0 ? items.slice(hidden) : items
  const first = visible[0]?.key
  const renderFrom = (index: number) => setTop(seqOf(items[Math.max(0, index)]))

  // Rendered ones first; then a page from the server, shown as it arrives.
  const showMore = () => {
    const el = ref.current
    if (!el || growFromRef.current !== null || (hidden === 0 && !earlier)) return
    const mark = { height: el.scrollHeight, first }
    growFromRef.current = mark
    if (hidden > 0) return renderFrom(hidden - PAGE)
    // Held where it is, so the page lands above unrendered until revealed.
    setTop(visible[0] ? seqOf(visible[0]) : null)
    revealRef.current = true
    // Nothing came, or it failed: let the next scroll try again.
    const done = () =>
      requestAnimationFrame(() => {
        revealRef.current = false
        if (growFromRef.current === mark) growFromRef.current = null
      })
    loadEarlier().then(done, done)
  }

  useLayoutEffect(() => {
    const el = ref.current
    const from = growFromRef.current
    // A page that has arrived but is not rendered yet: wait for it.
    if (!el || from === null || first === from.first || revealRef.current) return
    growFromRef.current = null
    el.scrollTop += el.scrollHeight - from.height
  }, [first])

  // The gap is filled from the side the reader comes from, so the page lands
  // between them and the gap and the gap moves away. Coming up from the live
  // end (the gap in the upper half of the screen, or above it), the page
  // lands above what they read and would push it down by its height.
  const gapFromRef = useRef<number | null>(null)
  const gapKey = items.find((item) => item.kind === "gap")?.key
  const fill = useCallback(() => {
    const el = ref.current
    const gap = ref.current?.querySelector("[data-gap]")
    if (!el || !gap) return Promise.resolve()
    const view = el.getBoundingClientRect()
    const fromBelow = gap.getBoundingClientRect().top < view.top + view.height / 2
    if (fromBelow) gapFromRef.current = el.scrollHeight
    return fillGap(fromBelow)
  }, [fillGap])
  useLayoutEffect(() => {
    const el = ref.current
    const from = gapFromRef.current
    if (!el || from === null) return
    gapFromRef.current = null
    el.scrollTop += el.scrollHeight - from
  }, [gapKey])

  // After the effect above, which so waits for this render's page to show.
  useLayoutEffect(() => {
    if (!revealRef.current || hidden === 0) return
    revealRef.current = false
    setTop(seqOf(items[Math.max(0, hidden - PAGE)]))
  }, [hidden, items])

  // A jump: render down to the target, stop following the end, and bring it
  // to the middle of the screen, marked for a moment.
  const reachedRef = useRef<number | null>(null)
  const [marked, setMarked] = useState<string | null>(null)
  useLayoutEffect(() => {
    if (!target || reachedRef.current === target.at) return
    const index = items.findIndex((item) => item.key === target.key)
    if (index < 0) return
    if (index < hidden) {
      setTop(seqOf(items[Math.max(0, index - 10)]))
      return
    }
    const el = ref.current?.querySelector("[data-target]")
    if (!el) return
    reachedRef.current = target.at
    pinnedRef.current = false
    setPinned(false)
    el.scrollIntoView({ block: "center" })
    setMarked(target.key)
  }, [target, items, hidden])
  useEffect(() => {
    if (!marked) return
    const t = window.setTimeout(() => setMarked(null), 2500)
    return () => window.clearTimeout(t)
  }, [marked])

  const measure = () => {
    const el = ref.current
    if (el) setFar(el.scrollHeight - el.scrollTop - el.clientHeight > el.clientHeight)
  }

  const onScroll = () => {
    const el = ref.current
    if (!el) return
    measure()
    const atBottom = el.scrollHeight - el.scrollTop - el.clientHeight < 80
    if (el.scrollTop < NEAR_TOP) showMore()
    if (jumpingRef.current) {
      if (!atBottom) return
      jumpingRef.current = false
    }
    pinnedRef.current = atBottom
    setPinned(atBottom)
  }

  // The user taking over mid-jump wins.
  const cancelJump = () => {
    jumpingRef.current = false
  }

  const follow = () => {
    const el = ref.current
    if (el && pinnedRef.current) el.scrollTop = el.scrollHeight - el.clientHeight
  }

  // The last message sent, undefined until the first look. Sending one is
  // wanting to see the answer, as in Messages: wherever the reader was, the
  // end is followed again.
  const sentRef = useRef<string | null | undefined>(undefined)
  useLayoutEffect(() => {
    const sent = items.findLast((item) => item.kind === "user")?.key ?? null
    if (sentRef.current !== undefined && sent !== sentRef.current) {
      pinnedRef.current = true
      setPinned(true)
    }
    sentRef.current = sent
    follow()
    measure()
  }, [items])


  // The scroller's own height, which the composer growing or shrinking
  // changes (and a resized window or tile): the end stays in sight if it was
  // followed, and otherwise what was just above the foot stays there.
  const clientRef = useRef<number | null>(null)
  useEffect(() => {
    const el = ref.current
    if (!el) return
    const observer = new ResizeObserver(() => {
      const shrunk = (clientRef.current ?? el.clientHeight) - el.clientHeight
      clientRef.current = el.clientHeight
      if (shrunk === 0) return
      if (pinnedRef.current) follow()
      else el.scrollTop += shrunk
      measure()
    })
    observer.observe(el)
    return () => observer.disconnect()
  }, [])

  const toBottom = () => {
    const el = ref.current
    if (!el) return
    // Pinned straight away, not when the smooth scroll lands: output arriving
    // mid-scroll should be followed, not left behind.
    pinnedRef.current = true
    setPinned(true)
    jumpingRef.current = true
    // A long transcript is tens of thousands of pixels: smooth all the way it
    // takes seconds. Cut to a screen above the end, then glide the rest, which
    // still shows which way it went.
    const end = el.scrollHeight - el.clientHeight
    if (end - el.scrollTop > el.clientHeight * 2) el.scrollTop = end - el.clientHeight
    el.scrollTo({ top: end, behavior: "smooth" })
  }

  return (
    // Holds the scroller and the button floating over its bottom edge, which
    // cannot live inside the scroller without scrolling away with it.
    <div className="relative flex min-h-0 flex-1 flex-col">
      <div
        // Kept in place by hand when something lands above (`growFromRef`),
        // as WebKit has no scroll anchoring: Chrome's own on top of that
        // moved it twice.
        className="min-h-0 flex-1 overflow-y-auto [overflow-anchor:none]"
        ref={ref}
        onScroll={onScroll}
        onWheel={cancelJump}
        onTouchStart={cancelJump}
      >
        {/* The scroll container is the outer element and the measure is this
            one, so the scrollbar stays at the window edge while prose, tool
            calls and turn lines share a single column.

            Every child is `shrink-0`: a column flex container shrinks its
            children before it scrolls, so once a conversation outgrew the
            viewport every entry got squashed — a clipped one down to nothing.
            `min-h-full` lets a short conversation centre its empty state. */}
        <div className="mx-auto flex min-h-full w-full max-w-3xl flex-col gap-4 px-4 pt-6 pb-8 *:shrink-0 max-sm:px-3">
          {(hidden > 0 || earlier) && (
            // Scrolling up gets here first and loads more on its own; this is
            // for `gg`, which lands on it, and for anyone who would rather click.
            <Button variant="ghost" size="sm" className="self-center text-muted-foreground" onClick={showMore}>
              {hidden > 0 ? `${hidden} earlier` : "Earlier"}
            </Button>
          )}

          {items.length === 0 && (
            <div className="m-auto text-muted-foreground">Send a message to start.</div>
          )}

          {visible.map((item) =>
            item.kind === "gap" ? (
              <Gap key={item.key} fill={fill} />
            ) : item.key === target?.key ? (
              // The one wrapper, so the jump has something to find and mark.
              <div
                key={item.key}
                data-target
                className={
                  "flex flex-col rounded-xl ring-offset-4 ring-offset-background transition-shadow duration-700" +
                  (marked === item.key ? " ring-2 ring-primary/50" : "")
                }
              >
                <Item item={item} />
              </div>
            ) : (
              <Item key={item.key} item={item} />
            ),
          )}
        </div>
      </div>

      {!pinned && far && (
        <Button
          variant="outline"
          size="icon"
          className="absolute bottom-3 left-1/2 z-10 -translate-x-1/2 rounded-full bg-background shadow-md dark:bg-background"
          onClick={toBottom}
          title="Jump to the latest"
          aria-label="Jump to the latest"
        >
          <HugeiconsIcon icon={ArrowDown02Icon} />
        </Button>
      )}
    </div>
  )
}

/**
 * The seq an item starts at, from its key: `e<seq>` for an event, `g<key>`
 * for a folded stretch, `gap<after>-<before>` between a jump and the live end. Still
 * streaming or not yet acknowledged, it is past everything held.
 */
function seqOf(item: TimelineItem | undefined): number {
  const m = item && /^(?:g?e(\d+)|gap(\d+)-\d+)$/.exec(item.key)
  if (!m) return Infinity
  return m[1] !== undefined ? Number(m[1]) : Number(m[2]) + 0.5
}

/**
 * What a jump left unfetched between the stretch it landed in and the live
 * end. Fetched a page at a time as it scrolls into view; the button is for
 * when it is already in view and nothing scrolls.
 */
function Gap({ fill }: { fill: () => Promise<void> }) {
  const ref = useRef<HTMLButtonElement>(null)
  const busyRef = useRef(false)
  const load = () => {
    if (busyRef.current) return
    busyRef.current = true
    fill().finally(() => {
      busyRef.current = false
    })
  }
  useEffect(() => {
    const el = ref.current
    if (!el) return
    const seen = new IntersectionObserver((entries) => entries.some((e) => e.isIntersecting) && load(), {
      rootMargin: "600px 0px",
    })
    seen.observe(el)
    return () => seen.disconnect()
  })
  return (
    <Button ref={ref} data-gap variant="ghost" size="sm" className="self-center text-muted-foreground" onClick={load}>
      More
    </Button>
  )
}
