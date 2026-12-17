import * as React from "react"
import { createPortal } from "react-dom"
import { createRoot } from "react-dom/client"
import { authHeaders, getToken } from "../api"
import { on, type LoomEvents } from "./bus"
import { fail, override, seal, unmatched, type Override } from "./registry"

/**
 * Plugins: each `web/loom-plugins/*.js` of an app, run in the browser's Loom
 * itself, with the whole page in reach — Loom is single-tenant, and an app's
 * server can do anything already. `docs/plugins.md` is the guide for writing
 * one.
 *
 * Every page load asks for the list (`GET /api/plugins`, `Loom.Apps` looking
 * at the disk) and runs them before the UI's own modules load, which
 * `extensible` needs; so a plugin added, changed or switched off by its app
 * takes effect at the next reload. Without an answer soon (offline, signed
 * out) it runs the list it was last given.
 *
 * `?safe=1` in the address loads none, for a page a plugin has broken; each
 * can also be turned off on this device in Settings → Plugins.
 */

export type PluginApi = {
  /** The app this plugin belongs to. */
  app: { name: string; title: string; url: string }
  /** This plugin: `id` is `<app>/<file without .js>`. */
  plugin: { id: string; name: string }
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

/** One plugin, as `Loom.Apps.plugins/0` lists it. */
export type Plugin = {
  id: string
  name: string
  app: string
  title: string
  url: string
  // Loom's copy, named by its bytes.
  src: string
}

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

/** What each plugin did at this page load, by id. */
export const loaded = new Map<string, { plugin: Plugin; state: PluginState }>()

function read<T>(key: string, fallback: T): T {
  try {
    return JSON.parse(localStorage.getItem(key) ?? "") ?? fallback
  } catch {
    return fallback
  }
}

/** The ids turned off on this device. */
export const offHere = () => new Set(read<string[]>(OFF_KEY, []))

export function setOffHere(id: string, off: boolean) {
  const ids = offHere()
  if (off) ids.add(id)
  else ids.delete(id)
  localStorage.setItem(OFF_KEY, JSON.stringify([...ids]))
}

/** The server's list now, remembered for a load that gets no answer; null without one. */
export async function fetchPlugins(): Promise<Plugin[] | null> {
  if (!getToken()) return null
  try {
    const res = await within(fetch("/api/plugins", { headers: authHeaders() }), "GET /api/plugins", LIST_TIMEOUT_MS)
    if (!res.ok) return null
    const { plugins }: { plugins: Plugin[] } = await res.json()
    localStorage.setItem(LIST_KEY, JSON.stringify(plugins))
    return plugins
  } catch {
    return null
  }
}

/** Run every plugin's `activate`, in the list's order; then no more overrides. */
export async function loadPlugins() {
  if (safe) return seal()
  const off = offHere()
  const all = (await fetchPlugins()) ?? read<Plugin[]>(LIST_KEY, [])
  const list = all.filter((p) => {
    if (off.has(p.id)) loaded.set(p.id, { plugin: p, state: "off" })
    return !off.has(p.id)
  })

  // Fetched side by side, run one after another: the order is what decides
  // which plugin's override wraps which.
  const modules = list.map((p) => within(import(/* @vite-ignore */ p.src), `loading ${p.id}`))
  for (const [i, p] of list.entries()) {
    try {
      const mod = await modules[i]
      if (typeof mod.activate !== "function") throw new Error(`${p.id}.js exports no activate(api)`)
      await within(Promise.resolve(mod.activate(apiFor(p))), "activate()")
      loaded.set(p.id, { plugin: p, state: "on" })
    } catch (error) {
      loaded.set(p.id, { plugin: p, state: "failed" })
      fail({ plugin: p.id, component: "activate", error })
    }
  }
  seal()
}

/** After the UI has loaded: overrides that matched no component. */
export function checkNames() {
  for (const name of unmatched()) console.warn(`[loom plugins] no component is named ${name}`)
}

function apiFor(p: Plugin): PluginApi {
  return {
    app: { name: p.app, title: p.title, url: p.url },
    plugin: { id: p.id, name: p.name },
    React,
    ReactDOM: { createRoot, createPortal },
    override: (name, render) => override(p.id, name, render),
    on: (type, fn) => on(p.id, type, fn),
    css: (text) => {
      const style = document.createElement("style")
      style.dataset.plugin = p.id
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
