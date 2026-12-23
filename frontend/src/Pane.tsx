import { HugeiconsIcon, type IconSvgElement } from "@hugeicons/react"
import { Maximize01Icon, Minimize01Icon, SquareArrowUpRightIcon } from "@hugeicons/core-free-icons"
import type { ComponentProps, ReactNode } from "react"
import { Button, buttonVariants } from "@/components/ui/button"
import { cn } from "cn"
import { native } from "./native"
import { useWindow } from "./windowContext"

/**
 * The bar over each window on the desk but the chat's — the canvas, the
 * browser, the apps, each terminal: its title on the left, its buttons on the right,
 * in the chat header's type and colours.
 *
 * A bar along the desk's top (`main` off the desk) is as tall as the chat's
 * and the sidebar's (`--head-h`), so their bottom edges make one line across
 * the window; a window under another gets a slimmer one. On a touch screen in a
 * card it keeps clear of the round corners; on a phone, where the column has
 * the screen and its own safe-area padding, it is a plain 52px. `pane-head`
 * is what the hidden-title-bar rules in App.css find it by.
 */
export function PaneHead({
  main,
  title,
  children,
}: {
  main?: boolean
  title: ReactNode
  children?: ReactNode
}) {
  const win = useWindow()
  // In the iOS app the head is the app's glass; see ios/Pane.tsx.
  if (native) return null
  // On the desk, a bar along its top is as tall as the sidebar's; the bar is
  // what the window is dragged by.
  const tall = win ? win.top : main
  return (
    <div
      className={cn(
        "pane-head flex h-10 shrink-0 items-center gap-2 border-b bg-background pr-1.5 pl-3 font-sans text-sm text-muted-foreground pointer-coarse:h-[52px] sm:pointer-coarse:pr-3.5 sm:pointer-coarse:pl-5",
        tall && "pane-head-main h-(--head-h) pointer-coarse:h-(--head-h) max-sm:h-[52px]!",
      )}
      {...win?.drag}
    >
      <div className="flex min-w-0 flex-1 items-center gap-1.5 pointer-coarse:gap-2">
        {title}
      </div>
      <div className="flex shrink-0 items-center gap-0.5 pointer-coarse:gap-1">{children}</div>
    </div>
  )
}

/** The pane's name, cut short rather than pushing its buttons out. */
export function PaneTitle({ children, hint }: { children: ReactNode; hint?: string }) {
  return (
    <span className="pane-title truncate font-medium text-foreground pointer-coarse:text-base" title={hint}>
      {children}
    </span>
  )
}

const PANE_BUTTON = "text-muted-foreground aria-pressed:bg-muted aria-pressed:text-foreground"

/** A bar's icon button; `pressed` for one that is a switch, shown on. */
export function PaneButton({
  icon,
  pressed,
  className,
  ...props
}: Omit<ComponentProps<typeof Button>, "children"> & { icon: IconSvgElement; pressed?: boolean }) {
  return (
    <Button
      variant="ghost"
      size="icon-sm"
      aria-pressed={pressed}
      className={cn(PANE_BUTTON, className)}
      {...props}
    >
      <HugeiconsIcon icon={icon} />
    </Button>
  )
}

/** The same, as a link. */
export function PaneLink({ icon, className, ...props }: ComponentProps<"a"> & { icon: IconSvgElement }) {
  return (
    <a className={cn(buttonVariants({ variant: "ghost", size: "icon-sm" }), PANE_BUTTON, className)} {...props}>
      <HugeiconsIcon icon={icon} />
    </a>
  )
}

/** A word in the middle of an empty or failed pane. */
export function PaneNote({ failed, children }: { failed?: boolean; children: ReactNode }) {
  return (
    <div className={cn("px-6 py-8 text-center font-sans text-sm text-muted-foreground", failed && "text-destructive")}>
      {children}
    </div>
  )
}

/**
 * A window's own two, beside its close: into a browser window of its own,
 * and filling the desk. Neither on a phone, nor in a window already popped
 * out, which has nothing to fill.
 */
export function WindowButtons({
  narrow,
  maximized,
  onToggleMaximized,
  esc = "Esc",
}: {
  narrow: boolean
  maximized: boolean
  onToggleMaximized: () => void
  // How Esc is said to give the others back.
  esc?: string
}) {
  const win = useWindow()
  if (narrow || win?.popped) return null
  return (
    <>
      {win?.popOut && <PaneButton icon={SquareArrowUpRightIcon} onClick={win.popOut} title="Into a window of its own" />}
      <PaneButton
        icon={maximized ? Minimize01Icon : Maximize01Icon}
        onClick={onToggleMaximized}
        title={maximized ? `Back among the other windows (${esc})` : "Fill the desk"}
      />
    </>
  )
}
