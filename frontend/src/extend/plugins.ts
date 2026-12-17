import * as React from "react"
import { createPortal } from "react-dom"
import { createRoot } from "react-dom/client"
import { authHeaders, getToken, type AppInfo } from "../api"
import { emit, on, type LoomEvents } from "./bus"
import { fail, override, seal, unmatched, type Override } from "./registry"

/**
 * Plugins: an app's `web/loom-plugin.js`, run in the browser's Loom itself,
 * with the whole page in reach — Loom is single-tenant, and an app's server
 * can do anything already. `docs/plugins.md` is the guide for writing one.
 *
 * `Loom.Apps` keeps a copy of each app's plugin under a name that changes
 * with its bytes (`AppInfo.plugin`). Every page load asks for the list
 * (`GET /api/plugins`) and runs them before the UI's own modules load, which
 * `extensible` needs; so a plugin added, changed or removed takes effect at
 * the next reload. Without an answer soon (offline, signed out) it runs the
 * list it was last given, kept from that request and from the `apps` push.
 *
 * `?safe=1` in the address loads none, for a page a plugin has broken; a
 * plugin can also be turned off on this device in Settings → Plugins.
 */

export type PluginApi = {
  /** The app this plugin belongs to. */
  app: { name: string; title: string; url: string }
  /** Loom's own React: a plugin must not bring another. */
  React: typeof React
  ReactDOM: { createRoot: typeof createRoot; createPortal: typeof createPortal }
  /** Replace a component, by its name in React's devtools; see `registry.ts`. */
  override: <P = any>(name: string, render: Override<P>) => void
  /** Listen to what the server pushes; returns the unsubscribe. */
  on: <K extends keyof LoomEvents>(type: K, fn: (payload: LoomEvents[K]) => void) => () => void
  /** Add a stylesheet to the page; returns its removal. */
  css: (text: string) => () => void
  /** The address of a file in the app's `web/`. */
  asset: (path: string) => string
}

type Remembered = Pick<AppInfo, "name" | "title" | "url"> & { plugin: string }

export type PluginState = "on" | "off" | "failed"

const LIST_KEY = "loom_plugins"
const OFF_KEY = "loom_plugins_off"
// Long enough for a slow phone line, short enough that a dead one does not
// keep Loom from opening.
const TIMEOUT_MS = 4000
// The list, which every load waits for: past this, the remembered one.
const LIST_TIMEOUT_MS = 1500

/** Set when the page loaded with `?safe=1`. */
export const safe = new URLSearchParams(location.search).has("safe")

/** What each plugin did at this page load, by app name. */
export const loaded = new Map<string, { plugin: string; state: PluginState }>()

function read<T>(key: string, fallback: T): T {
  try {
    return JSON.parse(localStorage.getItem(key) ?? "") ?? fallback
  } catch {
    return fallback
  }
}

export const offHere = () => new Set(read<string[]>(OFF_KEY, []))

export function setOffHere(name: string, off: boolean) {
  const names = offHere()
  if (off) names.add(name)
  else names.delete(name)
  localStorage.setItem(OFF_KEY, JSON.stringify([...names]))
}

/** The apps list as pushed: remembered for the next load, and told to the plugins. */
export function appsArrived(apps: AppInfo[]) {
  const list: Remembered[] = apps.flatMap((a) =>
    a.plugin ? [{ name: a.name, title: a.title, url: a.url, plugin: a.plugin }] : [],
  )
  localStorage.setItem(LIST_KEY, JSON.stringify(list))
  emit("apps", apps)
}

// The server's list, remembered; else the one remembered before.
async function current(): Promise<Remembered[]> {
  if (getToken()) {
    try {
      const res = await within(fetch("/api/plugins", { headers: authHeaders() }), "GET /api/plugins", LIST_TIMEOUT_MS)
      if (res.ok) {
        const { plugins }: { plugins: Remembered[] } = await res.json()
        localStorage.setItem(LIST_KEY, JSON.stringify(plugins))
        return plugins
      }
    } catch {
      // Offline or slow: what we had.
    }
  }
  return read<Remembered[]>(LIST_KEY, [])
}

/** Run every remembered plugin's `activate`, in the apps' order; then no more overrides. */
export async function loadPlugins() {
  if (safe) return seal()
  const off = offHere()
  const list = (await current()).filter((p) => {
    if (off.has(p.name)) loaded.set(p.name, { plugin: p.plugin, state: "off" })
    return !off.has(p.name)
  })

  // Fetched side by side, run one after another: the order is what decides
  // which plugin's override wraps which.
  const modules = list.map((p) => within(import(/* @vite-ignore */ p.plugin), `loading ${p.plugin}`))
  for (const [i, p] of list.entries()) {
    try {
      const mod = await modules[i]
      if (typeof mod.activate !== "function") throw new Error("loom-plugin.js exports no activate(api)")
      await within(Promise.resolve(mod.activate(apiFor(p))), "activate()")
      loaded.set(p.name, { plugin: p.plugin, state: "on" })
    } catch (error) {
      loaded.set(p.name, { plugin: p.plugin, state: "failed" })
      fail({ plugin: p.name, component: "activate", error })
    }
  }
  seal()
}

/** After the UI has loaded: overrides that matched no component. */
export function checkNames() {
  for (const name of unmatched()) console.warn(`[loom plugins] no component is named ${name}`)
}

function apiFor(p: Remembered): PluginApi {
  return {
    app: { name: p.name, title: p.title, url: p.url },
    React,
    ReactDOM: { createRoot, createPortal },
    override: (name, render) => override(p.name, name, render),
    on: (type, fn) => on(p.name, type, fn),
    css: (text) => {
      const style = document.createElement("style")
      style.dataset.plugin = p.name
      style.textContent = text
      document.head.append(style)
      return () => style.remove()
    },
    asset: (path) => new URL(path.replace(/^\/+/, ""), p.url).href,
  }
}

function within<T>(promise: Promise<T>, what: string, ms = TIMEOUT_MS): Promise<T> {
  return Promise.race([
    promise,
    new Promise<never>((_, reject) => setTimeout(() => reject(new Error(`${what}: no answer in ${ms} ms`)), ms)),
  ])
}
