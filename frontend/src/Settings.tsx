import { Cancel01Icon, PuzzleIcon, SecurityCheckIcon, Settings01Icon } from "@hugeicons/core-free-icons"
import { HugeiconsIcon, type IconSvgElement } from "@hugeicons/react"
import { useEffect, useReducer, useState, type ReactNode } from "react"
import { Button } from "@/components/ui/button"
import { Dialog, DialogClose, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog"
import {
  Sidebar,
  SidebarContent,
  SidebarGroup,
  SidebarGroupContent,
  SidebarMenu,
  SidebarMenuButton,
  SidebarMenuItem,
  SidebarProvider,
} from "@/components/ui/sidebar"
import { Switch } from "@/components/ui/switch"
import { ToggleGroup, ToggleGroupItem } from "@/components/ui/toggle-group"
import { fetchPlugins, loaded, offHere, safe, setOffHere, type Plugin } from "./extend/plugins"
import { failures, onFailure } from "./extend/registry"
import type { Push } from "./push"
import { SecurityPanel } from "./Security"
import { setThemePref, useThemePref, type ThemePref } from "./theme"
import { useNarrow } from "./useNarrow"
import { useViewportReadout } from "./readout"

type Section = "general" | "plugins" | "sign-in"

const SECTIONS: { id: Section; label: string; icon: IconSvgElement }[] = [
  { id: "general", label: "General", icon: Settings01Icon },
  { id: "plugins", label: "Plugins", icon: PuzzleIcon },
  { id: "sign-in", label: "Sign-in", icon: SecurityCheckIcon },
]

/**
 * Settings, with its sections down the left as shadcn's settings dialog has
 * them; a phone has no width for that, so they go across the top instead.
 *
 * General is this device's own: theme and notifications. Plugins are the
 * apps' code in this page, each of which can be turned off on this device.
 * Sign-in is this Loom's: how it is signed in to. The user's machines have a
 * dialog of their own, Devices.
 */
export function SettingsDialog({
  open,
  onOpenChange,
  push,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  push: Push
}) {
  const [section, setSection] = useState<Section>("general")
  const narrow = useNarrow()

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent
        showCloseButton={false}
        className="flex h-[min(34rem,calc(100dvh-2rem))] flex-col gap-0 overflow-hidden p-0 sm:max-w-[46rem] max-sm:h-dvh max-sm:max-w-none max-sm:rounded-none max-sm:pt-[env(safe-area-inset-top)] max-sm:pb-[env(safe-area-inset-bottom)] max-sm:ring-0">
        <DialogTitle className="sr-only">Settings</DialogTitle>
        <DialogDescription className="sr-only">This device's preferences, and sign-in.</DialogDescription>
        <SidebarProvider className="min-h-0 flex-1 items-stretch">
          {!narrow && (
            <Sidebar collapsible="none" className="w-48 border-r">
              <SidebarContent>
                <SidebarGroup>
                  <SidebarGroupContent>
                    <SidebarMenu>
                      {SECTIONS.map((s) => (
                        <SidebarMenuItem key={s.id}>
                          <SidebarMenuButton isActive={section === s.id} onClick={() => setSection(s.id)}>
                            <HugeiconsIcon icon={s.icon} />
                            <span>{s.label}</span>
                          </SidebarMenuButton>
                        </SidebarMenuItem>
                      ))}
                    </SidebarMenu>
                  </SidebarGroupContent>
                </SidebarGroup>
              </SidebarContent>
            </Sidebar>
          )}
          <main className="flex min-w-0 flex-1 flex-col overflow-hidden">
            <header className="flex h-14 shrink-0 items-center gap-2 px-5 pr-3 max-sm:pl-3">
              {narrow ? (
                <ToggleGroup
                  value={[section]}
                  onValueChange={(v: string[]) => v[0] && setSection(v[0] as Section)}
                  variant="outline"
                >
                  {SECTIONS.map((s) => (
                    <ToggleGroupItem key={s.id} value={s.id} className="pointer-coarse:h-10">
                      {s.label}
                    </ToggleGroupItem>
                  ))}
                </ToggleGroup>
              ) : (
                <h2 className="text-base font-medium">{SECTIONS.find((s) => s.id === section)!.label}</h2>
              )}
              {/* In the bar rather than over the corner, so on a phone it is
                  under the status bar with the rest. */}
              <DialogClose render={<Button variant="ghost" size="icon-sm" className="ml-auto" />}>
                <HugeiconsIcon icon={Cancel01Icon} />
                <span className="sr-only">Close</span>
              </DialogClose>
            </header>
            <div className="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto px-5 pb-5 max-sm:px-3">
              {section === "general" && <General push={push} />}
              {section === "plugins" && <Plugins />}
              {section === "sign-in" && <SecurityPanel />}
            </div>
          </main>
        </SidebarProvider>
      </DialogContent>
    </Dialog>
  )
}

const THEMES: { value: ThemePref; label: string }[] = [
  { value: "system", label: "System" },
  { value: "light", label: "Light" },
  { value: "dark", label: "Dark" },
  { value: "coolnight", label: "Cool Night" },
]

const PUSH_HINT: Record<Push["state"], string> = {
  on: "This device is notified when a turn ends.",
  off: "Get a notification on this device when a turn ends.",
  denied: "Notifications are blocked for this site in the browser's settings.",
  unsupported: "On an iPhone, add Loom to the Home Screen and open it from there to get notifications.",
}

function General({ push }: { push: Push }) {
  const pref = useThemePref()
  const [readout, setReadout] = useViewportReadout()
  return (
    <div className="flex flex-col divide-y rounded-xl border">
      <Row title="Theme" hint={pref === "system" ? "Follows this device's light or dark setting." : undefined}>
        <ToggleGroup
          value={[pref]}
          onValueChange={(v: string[]) => v[0] && setThemePref(v[0] as ThemePref)}
          variant="outline"
          size="sm"
          className="flex-wrap"
        >
          {THEMES.map((t) => (
            <ToggleGroupItem key={t.value} value={t.value} className="pointer-coarse:h-9">
              {t.label}
            </ToggleGroupItem>
          ))}
        </ToggleGroup>
      </Row>
      <Row title="Notifications" hint={push.error ?? PUSH_HINT[push.state]}>
        <Switch
          checked={push.state === "on"}
          onCheckedChange={push.toggle}
          disabled={push.busy || push.state === "denied" || push.state === "unsupported"}
        />
      </Row>
      {/* For chasing the Home Screen app's viewport bugs on the device. */}
      <Row title="Viewport readout" hint="Shows what the browser reports about the window, for debugging.">
        <Switch checked={readout} onCheckedChange={setReadout} />
      </Row>
    </div>
  )
}

/**
 * Every plugin, by app, and what it did at this page load: the list as it is
 * now, asked afresh, against what this page runs. Turning one off or on
 * takes a reload, as does one its app added, changed or switched off since:
 * they run before the UI loads (`extend/plugins.ts`).
 */
function Plugins() {
  const [, rerender] = useReducer((n: number) => n + 1, 0)
  const [now, setNow] = useState<Plugin[] | null>(null)
  useEffect(() => onFailure(rerender), [])
  useEffect(() => {
    let live = true
    fetchPlugins().then((list) => live && setNow(list ?? [...loaded.values()].map((l) => l.plugin)))
    return () => {
      live = false
    }
  }, [])
  if (now === null) return null

  const off = offHere()
  // Those this page runs and those a reload would; gone ones too, until then.
  const shown = [...now, ...[...loaded.values()].map((l) => l.plugin).filter((p) => !now.some((n) => n.id === p.id))]
  const ran = (p: Plugin) => {
    const l = loaded.get(p.id)
    return l && l.state !== "off" ? l.plugin.src : null
  }
  const wants = (p: Plugin) => {
    const n = now.find((x) => x.id === p.id)
    return n && !off.has(p.id) ? n.src : null
  }
  const stale = !safe && shown.some((p) => ran(p) !== wants(p))
  const apps = [...new Map(shown.map((p) => [p.app, p.title])).entries()]

  const hint = (p: Plugin) => {
    const crashed = failures.filter((f) => f.plugin === p.id)
    const state = loaded.get(p.id)?.state
    if (!now.some((n) => n.id === p.id)) return "Its app has switched it off; it stops at the next reload."
    if (crashed.length > 0)
      return `Failed in ${[...new Set(crashed.map((f) => f.component))].join(", ")}: ${String(crashed[0].error)}`
    if (off.has(p.id)) return "Off on this device."
    if (safe) return "Not running: safe mode."
    if (state === "on" && ran(p) === wants(p)) return "Running in this page."
    return "Runs from the next reload."
  }

  return (
    <>
      {safe && (
        <p className="text-sm text-muted-foreground">
          Safe mode: this page loaded without plugins. Open Loom without <code>?safe=1</code> to run them.
        </p>
      )}
      {shown.length === 0 ? (
        <p className="text-sm text-muted-foreground">
          No app has a plugin. Each <code>web/loom-plugins/*.js</code> of an app is one: code in this page, which can
          change any part of Loom's look.
        </p>
      ) : (
        apps.map(([app, title]) => (
          <section key={app} className="flex flex-col gap-2">
            <h3 className="px-1 text-sm font-medium text-muted-foreground">{title}</h3>
            <div className="flex flex-col divide-y rounded-xl border">
              {shown
                .filter((p) => p.app === app)
                .map((p) => (
                  <Row key={p.id} title={p.name} hint={hint(p)}>
                    <Switch
                      checked={!off.has(p.id)}
                      onCheckedChange={(on: boolean) => {
                        setOffHere(p.id, !on)
                        rerender()
                      }}
                    />
                  </Row>
                ))}
            </div>
          </section>
        ))
      )}
      {stale && (
        <div className="flex items-center gap-3">
          <span className="text-sm text-muted-foreground">Changes take effect when the page reloads.</span>
          <Button size="sm" variant="outline" onClick={() => location.reload()}>
            Reload
          </Button>
        </div>
      )}
    </>
  )
}

/** A setting: what it is and a word on it, its control on the right. */
export function Row({ title, hint, children }: { title: ReactNode; hint?: ReactNode; children?: ReactNode }) {
  return (
    // The control goes under the words when the two do not fit side by side.
    <div className="flex flex-wrap items-center gap-x-4 gap-y-2 px-4 py-3">
      <div className="flex min-w-40 flex-1 flex-col gap-0.5">
        <div className="text-sm font-medium">{title}</div>
        {hint && <div className="text-xs text-muted-foreground">{hint}</div>}
      </div>
      {children}
    </div>
  )
}
