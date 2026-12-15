import { Cancel01Icon, Maximize01Icon, Minimize01Icon } from "@hugeicons/core-free-icons"
import { HugeiconsIcon } from "@hugeicons/react"
import { useState } from "react"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { SidebarTrigger } from "@/components/ui/sidebar"
import type { Transcript } from "../agent"
import type { AgentBackend, AgentInfo } from "../api"
import { BackendIcon } from "../BackendIcon"
import { isComposing } from "../ime"
import { native } from "../native"
import { useWindow } from "../windowContext"
import { contextPressure, formatTokens } from "./format"

/**
 * The conversation's bar: its name and engine, how it is doing, how full its
 * context is; on the desk, the window's own buttons. The canvas and the
 * terminals are opened from the sidebar's foot, with the other windows.
 */
export function ChatHeader({
  session,
  transcript,
  onRename,
  maximized,
  onToggleMaximized,
  onClose,
}: {
  session: AgentInfo
  transcript: Transcript
  onRename: (title: string) => void
  maximized?: boolean
  onToggleMaximized?: () => void
  onClose?: () => void
}) {
  const win = useWindow()
  // The iOS app draws this bar itself, in glass over the page; see native.ts.
  if (native) return null
  const pressure = contextPressure(transcript)

  return (
    // `.chat-header` keeps the bar's height in step with the sidebar's own
    // (`--head-h`, App.css) and lets Cool Night draw its rule under it. On a
    // phone it also clears the status bar.
    <header
      className={
        "chat-header flex h-(--head-h) shrink-0 items-center gap-2 border-b bg-background px-3 sm:pointer-coarse:px-5 max-sm:gap-1 max-sm:px-2 max-sm:pt-[max(0px,env(safe-area-inset-top))]" +
        // Lower on the desk, as slim as the other windows' bars there.
        (win && !win.top ? " sm:h-10" : "")
      }
      {...win?.drag}
    >
      {/* On a phone, the drawer's switch; on a desktop the sidebar has its
          own, in its rail. */}
      <SidebarTrigger size="icon" className="text-muted-foreground sm:hidden pointer-coarse:size-[48px]" title="Sidebar" />

      <Title
        title={session.title ?? session.id}
        backend={session.backend}
        profile={session.profile ?? null}
        onRename={onRename}
      />

      <div className="flex shrink-0 items-center gap-1.5">
        <StatusBadge status={transcript.status} />
        {transcript.contextTokens > 0 && (
          <Badge
            variant="outline"
            className={
              // Narrow, the name matters more; each turn's line has the number too.
              "tabular-nums @max-xl:hidden " +
              (pressure === "hot" ? "text-destructive" : pressure === "warm" ? "text-amber-500" : "text-muted-foreground")
            }
            title="How big the conversation is now, against the model's window"
          >
            {formatTokens(transcript.contextTokens)}
            {/* The window is fixed per model; on a phone the bar has no room
                for a number that never changes. */}
            {transcript.contextWindow ? (
              <span className="max-sm:hidden">{` / ${formatTokens(transcript.contextWindow)}`}</span>
            ) : null}
          </Badge>
        )}
        {/* Only with other windows beside it: alone, there is nothing to
            make room for. */}
        {win && !win.alone && onToggleMaximized && (
          <Button
            variant="ghost"
            size="icon"
            className="text-muted-foreground max-sm:hidden"
            onClick={onToggleMaximized}
            title={maximized ? "Back among the other windows (Esc)" : "Fill the desk"}
          >
            <HugeiconsIcon icon={maximized ? Minimize01Icon : Maximize01Icon} />
          </Button>
        )}
        {win && !win.alone && onClose && (
          <Button
            variant="ghost"
            size="icon"
            className="text-muted-foreground max-sm:hidden"
            onClick={onClose}
            title="Close this window (the session goes on, in the sidebar)"
          >
            <HugeiconsIcon icon={Cancel01Icon} />
          </Button>
        )}
      </div>
    </header>
  )
}

/**
 * The session name, editable in place.
 *
 * Renaming is loom-local — the title is a sidebar label, not conversation
 * state — so it never goes to the backend and needs no confirmation.
 */
function Title({
  title,
  backend,
  profile,
  onRename,
}: {
  title: string
  backend: AgentBackend
  profile: string | null
  onRename: (title: string) => void
}) {
  const [editing, setEditing] = useState(false)
  const [draft, setDraft] = useState(title)

  const commit = () => {
    const value = draft.trim()
    if (value !== "" && value !== title) onRename(value)
    setEditing(false)
  }

  return (
    <div className="flex min-w-0 flex-1 items-center gap-2 px-1">
      <BackendIcon backend={backend} />
      {editing ? (
        <input
          className="h-7 min-w-0 flex-1 rounded-md border border-ring bg-background px-2 text-sm font-medium outline-none max-sm:text-base pointer-coarse:h-9 pointer-coarse:text-base"
          value={draft}
          autoFocus
          onChange={(e) => setDraft(e.target.value)}
          onBlur={commit}
          onKeyDown={(e) => {
            if (isComposing(e)) return
            if (e.key === "Enter") commit()
            if (e.key === "Escape") {
              setDraft(title)
              setEditing(false)
            }
          }}
        />
      ) : (
        <span
          // `chat-name`: with the title bar hidden, only the name is not the
          // window's to drag (App.css), so a double-click renames here.
          className="chat-name truncate text-sm font-medium pointer-coarse:text-base pointer-coarse:font-semibold"
          title="Double-click to rename"
          onDoubleClick={() => {
            setDraft(title)
            setEditing(true)
          }}
        >
          {title}
        </span>
      )}
      {/* Which provider the session talks to, when it is not the default. */}
      {profile && (
        <Badge variant="outline" className="text-muted-foreground">
          {profile}
        </Badge>
      )}
    </div>
  )
}

// `starting` is the backend booting — seconds for a cold Claude Code process
// on a session's first turn, or the first after it idled. Saying so beats
// looking hung.
const STATUS: Record<string, { label: string; dot: string }> = {
  idle: { label: "idle", dot: "bg-muted-foreground/50" },
  starting: { label: "starting…", dot: "bg-amber-500 animate-pulse" },
  running: { label: "working", dot: "bg-emerald-500 animate-pulse" },
}

function StatusBadge({ status }: { status: string }) {
  const { label, dot } = STATUS[status] ?? { label: status, dot: "bg-muted-foreground/50" }
  return (
    <Badge variant="outline" className="gap-1.5 text-muted-foreground">
      <span className={"size-1.5 rounded-full " + dot} />
      {label}
    </Badge>
  )
}
