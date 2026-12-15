import {
  ArrowDown01Icon,
  ComputerPhoneSyncIcon,
  DashboardSquare01Icon,
  Delete02Icon,
  Folder01Icon,
  FolderAddIcon,
  FolderExportIcon,
  FolderOpenIcon,
  FolderRemoveIcon,
  Globe02Icon,
  MoreHorizontalIcon,
  PaintBrush03Icon,
  PencilEdit02Icon,
  Search01Icon,
  Settings01Icon,
  SquareTerminalIcon,
} from "@hugeicons/core-free-icons"
import { HugeiconsIcon } from "@hugeicons/react"
import { useEffect, useState } from "react"
import { Button } from "@/components/ui/button"
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip"
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible"
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuGroup,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuSub,
  DropdownMenuSubContent,
  DropdownMenuSubTrigger,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu"
import {
  Sidebar as Bar,
  SidebarContent,
  SidebarFooter,
  SidebarGroup,
  SidebarGroupContent,
  SidebarGroupLabel,
  SidebarHeader,
  SidebarMenu,
  SidebarMenuAction,
  SidebarMenuBadge,
  SidebarMenuButton,
  SidebarMenuItem,
  SidebarMenuSub,
  SidebarTrigger,
  useSidebar,
} from "@/components/ui/sidebar"
import type { AgentBackend, AgentInfo } from "./api"
import { listProfiles, type Profile } from "./api"
import { BackendIcon, type IconState } from "./BackendIcon"
import { cn } from "cn"
import { RenameInput } from "./Confirm"
import { dirName, filed, ROOT } from "./directories"
import { ago } from "./format"
import { isComposing } from "./ime"
import { dragSource } from "./drag"
import { useDragOrder } from "./useDragOrder"
import { lastActive } from "./useLobby"

// The directories unfolded in the sidebar, and whether the section itself is
// (it starts folded), on this device.
const UNFOLDED_KEY = "loom.unfolded"
const DIRS_OPEN_KEY = "loom.dirsOpen"

type Props = {
  sessions: AgentInfo[]
  activeId: string | null
  // The session whose name is being edited in its row, and where it goes.
  renamingId: string | null
  onRenamed: (id: string, title: string | null) => Promise<void>
  onSelect: (id: string) => void
  onCreate: (backend: AgentBackend, profile?: string) => void
  onDelete: (id: string) => void
  // A phone's "Move to directory": the picker over everything. A desktop moves
  // from the menu's own submenu, straight to `onMoveTo`.
  onMove: (id: string) => void
  onMoveTo: (id: string, directory: string) => Promise<void>
  onRenameDirectory: (from: string, to: string) => Promise<void>
  // The directories' order, shared by every device; a drag sends a new one.
  directoryOrder: string[]
  onOrderDirectories: (order: string[]) => void
  narrow: boolean
  onSearch: () => void
  // The session being worked in's canvas (none: nothing to show one for),
  // and the terminals, with how many shells run.
  canvasOpen: boolean
  canvasFor: string | null
  onToggleCanvas: () => void
  terminalOpen: boolean
  terminalCount: number
  onToggleTerminal: () => void
  browserOpen: boolean
  onToggleBrowser: () => void
  appsOpen: boolean
  onToggleApps: () => void
  onDevices: () => void
  onSettings: () => void
}

/**
 * The session list, as a card floating beside the conversation (a drawer on a
 * phone): making one at the top, the directories and Recents under it, and at
 * the foot, as a dock, what opens in windows of its own beside the
 * conversations — the canvas, the apps, the terminals, the browser, in the
 * iOS app's order — then the devices and the settings. Each of those can be
 * clicked to show or hide, or dragged to where on the desk it should open.
 * It is opened and closed from the conversation's bar.
 */
export function Sidebar({
  sessions,
  activeId,
  renamingId,
  onRenamed,
  onSelect,
  onCreate,
  onDelete,
  onMove,
  onMoveTo,
  onRenameDirectory,
  directoryOrder,
  onOrderDirectories,
  narrow,
  onSearch,
  canvasOpen,
  canvasFor,
  onToggleCanvas,
  terminalOpen,
  terminalCount,
  onToggleTerminal,
  browserOpen,
  onToggleBrowser,
  appsOpen,
  onToggleApps,
  onDevices,
  onSettings,
}: Props) {
  // Ages are relative, so they go stale without any new data. A local clock,
  // not a poll: nothing is fetched.
  // Shut to the rail (desktop), where the groups have no room to unfold
  // into: one icon for them all, listing them beside it.
  const { state, isMobile } = useSidebar()
  const railed = state === "collapsed" && !isMobile
  const [, setNow] = useState(0)
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), 30_000)
    return () => clearInterval(timer)
  }, [])
  // Directories first, in the order dragged into, each folded or unfolded as
  // last left on this device; then Recents, what is in none. The sessions in a
  // directory go by activity, like Recents; only the directories are dragged.
  const dirs = filed(sessions, directoryOrder)
  const drag = useDragOrder(dirs, onOrderDirectories)
  const root = sessions.filter((s) => (s.directory ?? ROOT) === ROOT)
  const [unfolded, setUnfolded] = useState<string[]>(() => {
    try {
      return JSON.parse(localStorage.getItem(UNFOLDED_KEY) ?? "[]") as string[]
    } catch {
      return []
    }
  })
  useEffect(() => localStorage.setItem(UNFOLDED_KEY, JSON.stringify(unfolded)), [unfolded])
  const [dirsOpen, setDirsOpen] = useState(() => localStorage.getItem(DIRS_OPEN_KEY) === "1")
  useEffect(() => localStorage.setItem(DIRS_OPEN_KEY, dirsOpen ? "1" : "0"), [dirsOpen])
  const fold = (dir: string) =>
    setUnfolded((open) => (open.includes(dir) ? open.filter((d) => d !== dir) : [...open, dir]))
  const [renamingDir, setRenamingDir] = useState<string | null>(null)
  const renameDir = async (from: string, name: string | null) => {
    setRenamingDir(null)
    const to = name === null ? "" : dirName(name)
    if (to === "" || to === from) return
    await onRenameDirectory(from, to)
    setUnfolded((open) => open.map((d) => (d === from ? to : d)))
  }

  const row = (s: AgentInfo) => (
    <SessionRow
      key={s.id}
      session={s}
      active={s.id === activeId}
      renaming={s.id === renamingId}
      dirs={dirs}
      narrow={narrow}
      onRenamed={(title) => onRenamed(s.id, title)}
      onSelect={() => onSelect(s.id)}
      onDelete={() => onDelete(s.id)}
      onMove={() => onMove(s.id)}
      onMoveTo={(dir) => onMoveTo(s.id, dir)}
    />
  )

  return (
    // Shut, a rail of icons along the window's edge, as VS Code's activity
    // bar is: the switch, a new chat, the sessions by their marks, the dock.
    // Tooltips name the rail's icons: soon after the pointer stops, and at
    // once moving on to the next.
    <TooltipProvider delay={150}>
    <Bar variant="floating" collapsible="icon">
      {/* The top row is the conversation bar's height, so the two line up
          across the window. On a touch screen everything sits further in
          from the card's edge, clear of its round corners. */}
      <SidebarHeader className="sidebar-head gap-1 pt-0 sm:pointer-coarse:px-3">
        <div className="flex h-[44px] items-center gap-0.5 border-b border-transparent pl-2 group-data-[collapsible=icon]:justify-center group-data-[collapsible=icon]:pl-0 sm:h-(--head-h)">
          <span className="flex-1 text-sm font-semibold tracking-tight group-data-[collapsible=icon]:hidden pointer-coarse:text-[17px]">
            Loom
          </span>
          <Button
            variant="ghost"
            size="icon-sm"
            className="text-muted-foreground group-data-[collapsible=icon]:hidden pointer-coarse:size-[48px]"
            onClick={onSearch}
            title="Search"
            aria-label="Search"
          >
            <HugeiconsIcon icon={Search01Icon} />
          </Button>
          {/* On a phone the drawer is opened from the conversation's bar, and
              shut by picking something or tapping beside it. */}
          {!narrow && (
            <Tooltip>
              <TooltipTrigger render={<SidebarTrigger className="text-muted-foreground" />} />
              <TooltipContent side={railed ? "right" : "bottom"}>{railed ? "Open the sidebar" : "Close the sidebar"}</TooltipContent>
            </Tooltip>
          )}
        </div>
        <SidebarMenu>
          {/* In the rail the top row has room for the switch alone: search
              comes under it, ahead of a new chat. */}
          <SidebarMenuItem className="hidden group-data-[collapsible=icon]:block">
            <SidebarMenuButton onClick={onSearch} tooltip="Search" aria-label="Search">
              <HugeiconsIcon icon={Search01Icon} />
              <span>Search</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
          <NewChat onCreate={onCreate} />
        </SidebarMenu>
      </SidebarHeader>

      <SidebarContent>
        {dirs.length > 0 && railed && (
          <SidebarGroup className="py-0">
            <SidebarGroupContent>
              <SidebarMenu>
                <GroupsMenu dirs={drag.order} sessions={sessions} onSelect={onSelect} />
              </SidebarMenu>
            </SidebarGroupContent>
          </SidebarGroup>
        )}
        {dirs.length > 0 && !railed && (
          <Collapsible open={dirsOpen} onOpenChange={setDirsOpen}>
            <SidebarGroup className="py-0 sm:pointer-coarse:px-3">
              <SidebarGroupLabel
                render={<CollapsibleTrigger />}
                className="group/label w-full hover:text-sidebar-foreground"
              >
                Groups
                <HugeiconsIcon
                  icon={ArrowDown01Icon}
                  className="ml-auto -rotate-90 transition-transform group-data-[panel-open]/label:rotate-0"
                />
              </SidebarGroupLabel>
              <CollapsibleContent>
                <SidebarGroupContent>
                  <SidebarMenu>
                    {drag.order.map((d) => {
                      const open = unfolded.includes(d)
                      const here = sessions
                        .filter((s) => s.directory === d)
                        .sort((a, b) => lastActive(b) - lastActive(a))
                      return (
                        <SidebarMenuItem key={d} className={drag.dragging === d ? "opacity-60" : undefined}>
                          {renamingDir === d ? (
                            <div className="flex h-8 items-center gap-2 px-2">
                              <HugeiconsIcon icon={Folder01Icon} className="size-4 shrink-0" />
                              <RenameInput value={d} stem={false} onDone={(name) => renameDir(d, name)} />
                            </div>
                          ) : (
                            // Held and dragged into order, so a div: the drag
                            // ignores presses that start on a button.
                            <SidebarMenuButton
                              render={<div role="button" tabIndex={0} />}
                              ref={drag.row(d)}
                              className="cursor-default touch-pan-y select-none"
                              onPointerDown={drag.start(d)}
                              onContextMenu={(e) => e.preventDefault()}
                              onClick={() => drag.clicked() || fold(d)}
                            >
                              <HugeiconsIcon icon={open ? FolderOpenIcon : Folder01Icon} />
                              <span className="min-w-0 flex-1 truncate">{d}</span>
                              {!open && (
                                <span className="text-xs text-muted-foreground tabular-nums pointer-coarse:text-[13px]">
                                  {here.length}
                                </span>
                              )}
                            </SidebarMenuButton>
                          )}
                          <DropdownMenu>
                            <DropdownMenuTrigger render={<SidebarMenuAction showOnHover title="More" />}>
                              <HugeiconsIcon icon={MoreHorizontalIcon} />
                            </DropdownMenuTrigger>
                            <DropdownMenuContent align="start" side={narrow ? "bottom" : "right"} className="w-44">
                              <DropdownMenuItem onClick={() => setRenamingDir(d)}>Rename</DropdownMenuItem>
                            </DropdownMenuContent>
                          </DropdownMenu>
                          {open && here.length > 0 && (
                            <SidebarMenuSub className="mr-0 pr-0">{here.map(row)}</SidebarMenuSub>
                          )}
                        </SidebarMenuItem>
                      )
                    })}
                  </SidebarMenu>
                </SidebarGroupContent>
              </CollapsibleContent>
            </SidebarGroup>
          </Collapsible>
        )}

        <SidebarGroup className="sm:pointer-coarse:px-3">
          {/* In the rail a label fades and slides up over what is above it, where
              it would still take the clicks: gone instead. */}
          {dirs.length > 0 && <SidebarGroupLabel className="group-data-[collapsible=icon]:hidden">Recents</SidebarGroupLabel>}
          <SidebarGroupContent>
            <SidebarMenu>{root.map(row)}</SidebarMenu>
          </SidebarGroupContent>
        </SidebarGroup>
      </SidebarContent>

      <SidebarFooter className="sm:pointer-coarse:px-3 sm:pointer-coarse:pb-4">
        <SidebarMenu>
          {/* What the session being worked in made, beside it. */}
          <SidebarMenuItem>
            <SidebarMenuButton
              isActive={canvasOpen}
              disabled={!canvasFor}
              onClick={onToggleCanvas}
              tooltip="Canvas"
              {...(narrow || !canvasFor ? {} : dragSource(() => ({ open: { kind: "canvas", session: canvasFor } })))}
            >
              <HugeiconsIcon icon={PaintBrush03Icon} />
              <span>Canvas</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
          {/* What the agents distilled into programs, in ~/apps/: no model runs
              when one is opened. */}
          <SidebarMenuItem>
            <SidebarMenuButton
              isActive={appsOpen}
              onClick={onToggleApps}
              tooltip="Apps"
              {...(narrow ? {} : dragSource(() => ({ open: { kind: "apps" } })))}
            >
              <HugeiconsIcon icon={DashboardSquare01Icon} />
              <span>Apps</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
          {/* Shells on this server or a device, opened in the home directory;
              hiding them leaves them running. */}
          <SidebarMenuItem>
            <SidebarMenuButton
              isActive={terminalOpen}
              onClick={onToggleTerminal}
              tooltip={`Terminals · ${terminalCount || "none"} running`}
              {...(narrow ? {} : dragSource(() => ({ terminal: true })))}
            >
              <HugeiconsIcon icon={SquareTerminalIcon} />
              <span>Terminals</span>
            </SidebarMenuButton>
            {terminalCount > 0 && <SidebarMenuBadge>{terminalCount}</SidebarMenuBadge>}
          </SidebarMenuItem>
          {/* Loom's own browser, the one agents drive: taking it over is how a
              site gets logged in to once and stays logged in. */}
          <SidebarMenuItem>
            <SidebarMenuButton
              isActive={browserOpen}
              onClick={onToggleBrowser}
              tooltip="Browser"
              {...(narrow ? {} : dragSource(() => ({ open: { kind: "browser" } })))}
            >
              <HugeiconsIcon icon={Globe02Icon} />
              <span>Browser</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
          {/* The user's machines: their screens and terminals, and
              installing loom-node on them. */}
          <SidebarMenuItem>
            <SidebarMenuButton onClick={onDevices} tooltip="Devices">
              <HugeiconsIcon icon={ComputerPhoneSyncIcon} />
              <span>Devices</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
          {/* This device's preferences, and how this Loom is signed in to. */}
          <SidebarMenuItem>
            <SidebarMenuButton onClick={onSettings} tooltip="Settings">
              <HugeiconsIcon icon={Settings01Icon} />
              <span>Settings</span>
            </SidebarMenuButton>
          </SidebarMenuItem>
        </SidebarMenu>
      </SidebarFooter>
    </Bar>
    </TooltipProvider>
  )
}

// A working session's name: grey with a light sweeping over it, as a running
// step is in the conversation. The sweep is lighter than the text, so on the
// full-strength text of a row it would not show at all.
export const WORKING = " text-muted-foreground shimmer"

/**
 * One session: its backend's mark, at work or waiting to be read, its name, shimmering while its agent works (as the step under
 * way does in the conversation), and how long ago it last spoke; its menu at
 * the end.
 */
function SessionRow({
  session: s,
  active,
  renaming,
  dirs,
  narrow,
  onRenamed,
  onSelect,
  onDelete,
  onMove,
  onMoveTo,
}: {
  session: AgentInfo
  active: boolean
  renaming: boolean
  dirs: string[]
  narrow: boolean
  onRenamed: (title: string | null) => Promise<void>
  onSelect: () => void
  onDelete: () => void
  onMove: () => void
  onMoveTo: (dir: string) => Promise<void>
}) {
  const dir = s.directory ?? ROOT
  const working = s.status === "running" || s.status === "starting"
  const title = s.title ?? s.id

  return (
    <SidebarMenuItem>
      {renaming ? (
        <div className="flex h-8 items-center px-2 pointer-coarse:h-[44px]">
          <RenameInput value={title} stem={false} onDone={onRenamed} />
        </div>
      ) : (
        <SidebarMenuButton
          isActive={active}
          onClick={onSelect}
          tooltip={title}
          // Dragged onto the desk, it opens where it is dropped.
          {...(narrow ? {} : dragSource(() => ({ open: { kind: "chat", session: s.id } })))}
        >
          <BackendIcon backend={s.backend} state={working ? "running" : s.unread ? "unread" : "idle"} />
          <span className={"min-w-0 flex-1 truncate" + (working ? WORKING : "")} title={s.status}>
            {title}
          </span>
          <span
            className="text-xs text-muted-foreground tabular-nums pointer-coarse:text-[13px]"
            title={"last active " + new Date(lastActive(s)).toLocaleString()}
          >
            {ago(lastActive(s))}
          </span>
        </SidebarMenuButton>
      )}

      <DropdownMenu>
        <DropdownMenuTrigger render={<SidebarMenuAction showOnHover title="More" />}>
          <HugeiconsIcon icon={MoreHorizontalIcon} />
        </DropdownMenuTrigger>
        <DropdownMenuContent align="start" side={narrow ? "bottom" : "right"} className="w-52">
          <DropdownMenuItem variant="destructive" onClick={onDelete}>
            <HugeiconsIcon icon={Delete02Icon} />
            Delete
          </DropdownMenuItem>
          <DropdownMenuSeparator />
          {/* Where it is, over what moves it; a label needs a group round it. */}
          <DropdownMenuGroup>
            {dir !== ROOT && <DropdownMenuLabel className="truncate">{dir}</DropdownMenuLabel>}
            {narrow ? (
              <DropdownMenuItem onClick={onMove}>
                <HugeiconsIcon icon={FolderExportIcon} />
                Move to group
              </DropdownMenuItem>
            ) : (
              <DropdownMenuSub>
                <DropdownMenuSubTrigger>
                  <HugeiconsIcon icon={FolderExportIcon} />
                  Move to group
                </DropdownMenuSubTrigger>
                <DropdownMenuSubContent className="w-56">
                  <MoveTargets dirs={dirs} current={dir} onPick={onMoveTo} />
                </DropdownMenuSubContent>
              </DropdownMenuSub>
            )}
            {dir !== ROOT && (
              <DropdownMenuItem onClick={() => void onMoveTo(ROOT)}>
                <HugeiconsIcon icon={FolderRemoveIcon} />
                Remove from group
              </DropdownMenuItem>
            )}
          </DropdownMenuGroup>
        </DropdownMenuContent>
      </DropdownMenu>
    </SidebarMenuItem>
  )
}

/**
 * Where a session can go, in the row menu's submenu: a new directory, named in
 * the box, or one there is already. Making a directory is just moving
 * something into it — they are only prefixes, see `directories.ts`. A phone
 * picks from `MovePicker` instead.
 */
function MoveTargets({
  dirs,
  current,
  onPick,
}: {
  dirs: string[]
  current: string
  onPick: (dir: string) => Promise<void>
}) {
  const [typed, setTyped] = useState("")
  const [error, setError] = useState<string | null>(null)
  const others = dirs.filter((d) => d !== current)
  const pick = async (dir: string) => {
    if (dir === "" || dir === current) return
    try {
      await onPick(dir)
    } catch (e) {
      setError((e as Error).message)
    }
  }

  return (
    <>
      <label className="flex items-center gap-1.5 rounded-md px-1.5 py-1 text-sm focus-within:bg-accent">
        <HugeiconsIcon icon={FolderAddIcon} className="size-4 shrink-0 text-muted-foreground" />
        <input
          className="min-w-0 flex-1 bg-transparent outline-none placeholder:text-muted-foreground"
          placeholder="New group"
          value={typed}
          onChange={(e) => {
            setTyped(e.target.value)
            setError(null)
          }}
          onKeyDown={(e) => {
            // The menu's own keys (typeahead, arrows) are not for a text box.
            e.stopPropagation()
            if (isComposing(e) || e.key !== "Enter") return
            e.preventDefault()
            void pick(dirName(typed))
          }}
        />
      </label>
      {error && <div className="px-1.5 py-1 text-xs text-destructive">{error}</div>}
      {others.length > 0 && <DropdownMenuSeparator />}
      {others.map((d) => (
        <DropdownMenuItem key={d} onClick={() => void pick(d)}>
          <HugeiconsIcon icon={Folder01Icon} />
          <span className="truncate">{d}</span>
        </DropdownMenuItem>
      ))}
    </>
  )
}

/**
 * Creating a session means choosing an engine, so "New chat" asks which.
 *
 * The choice cannot be changed later — the conversation lives in that engine's
 * own store — so it is made explicitly rather than defaulted. New sessions
 * start in Recents; "Move to directory" files them.
 */
function NewChat({ onCreate }: { onCreate: (backend: AgentBackend, profile?: string) => void }) {
  const [profiles, setProfiles] = useState<Profile[]>([])
  const item = (backend: AgentBackend, label: string) => [
    <DropdownMenuItem key={backend} onClick={() => onCreate(backend)}>
      {label}
    </DropdownMenuItem>,
    ...profiles
      .filter((p) => p.backend === backend)
      .map((p) => (
        <DropdownMenuItem key={`${backend}/${p.name}`} onClick={() => onCreate(backend, p.name)}>
          {label} · {p.name}
        </DropdownMenuItem>
      )),
  ]

  return (
    <SidebarMenuItem>
      <DropdownMenu
        // Read each time the menu opens: profiles are files on the server,
        // added by hand or by the agent, with nothing to announce them.
        onOpenChange={(open) => {
          if (open) listProfiles().then(setProfiles, () => setProfiles([]))
        }}
      >
        <DropdownMenuTrigger render={<SidebarMenuButton tooltip="New chat" />}>
          <HugeiconsIcon icon={PencilEdit02Icon} />
          <span>New chat</span>
        </DropdownMenuTrigger>
        <DropdownMenuContent align="start" className="w-(--anchor-width) min-w-52">
          {item("claude_code", "Claude Code")}
          {item("codex", "Codex")}
          {item("kiro", "Kiro")}
          {item("antigravity", "Antigravity")}
        </DropdownMenuContent>
      </DropdownMenu>
    </SidebarMenuItem>
  )
}

const working = (s: AgentInfo) => s.status === "running" || s.status === "starting"

/** How a set of sessions is doing, as one: any at work, else any unread. */
function stateOf(list: AgentInfo[]): IconState {
  return list.some(working) ? "running" : list.some((s) => s.unread) ? "unread" : "idle"
}

/** A dot for sessions out of sight that are at work, or finished and unread. */
function Dot({ state, className }: { state: IconState; className?: string }) {
  if (state === "idle") return null
  return (
    <span
      className={cn(
        "size-1.5 shrink-0 rounded-full",
        state === "running" ? "animate-pulse bg-emerald-500" : "bg-sidebar-foreground",
        className,
      )}
    />
  )
}

/**
 * The groups, in the rail: one folder for them all, marked when a session
 * in any of them is at work or unread. Clicked, it lists them beside it, as
 * the rows' own menus open; each group lists its sessions beside that, to
 * open or drag onto the desk.
 */
function GroupsMenu({
  dirs,
  sessions,
  onSelect,
}: {
  dirs: string[]
  sessions: AgentInfo[]
  onSelect: (id: string) => void
}) {
  const inDir = (d: string) =>
    sessions.filter((s) => s.directory === d).sort((a, b) => lastActive(b) - lastActive(a))
  const all = stateOf(sessions.filter((s) => (s.directory ?? ROOT) !== ROOT))

  return (
    <SidebarMenuItem>
      <DropdownMenu>
        <DropdownMenuTrigger render={<SidebarMenuButton tooltip="Groups" />}>
          <span className="relative flex">
            <HugeiconsIcon icon={Folder01Icon} />
            <Dot state={all} className="absolute -top-0.5 -right-0.5" />
          </span>
          <span>Groups</span>
        </DropdownMenuTrigger>
        <DropdownMenuContent side="right" align="start" className="w-56">
          <DropdownMenuGroup>
            <DropdownMenuLabel>Groups</DropdownMenuLabel>
            {dirs.map((d) => {
              const here = inDir(d)
              return (
                <DropdownMenuSub key={d}>
                  <DropdownMenuSubTrigger>
                    <HugeiconsIcon icon={Folder01Icon} />
                    <span className="min-w-0 flex-1 truncate">{d}</span>
                    <Dot state={stateOf(here)} />
                    <span className="text-xs text-muted-foreground tabular-nums">{here.length}</span>
                  </DropdownMenuSubTrigger>
                  <DropdownMenuSubContent className="max-h-[70vh] w-64 overflow-y-auto">
                    {here.length === 0 ? (
                      <DropdownMenuItem disabled>Nothing in it</DropdownMenuItem>
                    ) : (
                      here.map((s) => (
                        <DropdownMenuItem
                          key={s.id}
                          onClick={() => onSelect(s.id)}
                          {...dragSource(() => ({ open: { kind: "chat", session: s.id } }))}
                        >
                          <BackendIcon backend={s.backend} state={working(s) ? "running" : s.unread ? "unread" : "idle"} />
                          <span className={"min-w-0 flex-1 truncate" + (working(s) ? WORKING : "")}>
                            {s.title ?? s.id}
                          </span>
                        </DropdownMenuItem>
                      ))
                    )}
                  </DropdownMenuSubContent>
                </DropdownMenuSub>
              )
            })}
          </DropdownMenuGroup>
        </DropdownMenuContent>
      </DropdownMenu>
    </SidebarMenuItem>
  )
}
