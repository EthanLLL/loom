import type { AgentEvent } from "../agent"
import type { AgentInfo, AppInfo } from "../api"

/**
 * What the browser hears from the server, for plugins to listen to as well:
 *
 *   - `session`: a session's summary, whenever its header changes
 *     (title, status, unread…); pushed for every session, on screen or not
 *   - `event`: an event of a session on screen, as it happens — a message,
 *     a tool call, a turn's end. A session not open in a window sends none.
 *   - `apps`: the whole Apps list, on every change
 *
 * A listener that throws is reported and kept.
 */
export type LoomEvents = {
  session: AgentInfo
  event: { session: string; event: AgentEvent }
  apps: AppInfo[]
}

type Listener<K extends keyof LoomEvents> = (payload: LoomEvents[K]) => void

const listeners = new Map<keyof LoomEvents, Set<{ plugin: string; fn: Listener<any> }>>()

export function on<K extends keyof LoomEvents>(plugin: string, type: K, fn: Listener<K>): () => void {
  const entry = { plugin, fn }
  let set = listeners.get(type)
  if (!set) listeners.set(type, (set = new Set()))
  set.add(entry)
  return () => void set.delete(entry)
}

export function emit<K extends keyof LoomEvents>(type: K, payload: LoomEvents[K]) {
  const set = listeners.get(type)
  if (!set) return
  for (const { plugin, fn } of set) {
    try {
      fn(payload)
    } catch (error) {
      console.error(`[loom plugin ${plugin}] on("${type}"):`, error)
    }
  }
}
