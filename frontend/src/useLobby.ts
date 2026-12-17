import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import type { Channel } from "phoenix"
import { emit } from "./extend/bus"
import { appsArrived } from "./extend/plugins"
import { getSocket } from "./socket"
import type { AgentInfo, AppInfo, Device, SearchHit } from "./api"

// Every session on screen: a desktop shows several side by side.
export type Watching = { endpoint: string; sessions: string[] }

type Lobby = {
  sessions: AgentInfo[]
  // The user's machines, in the order they were added. Online state is pushed
  // as they connect and drop.
  devices: Device[]
  // `Loom.Apps`, in the order the user keeps them.
  apps: AppInfo[]
  // The sidebar's directories as dragged, first to last; see `filed`.
  directoryOrder: string[]
  // A drag's result, the whole list: shown at once, then sent; every device,
  // this one included, gets it back from the server.
  orderDirectories: (order: string[]) => void
  upsertDevice: (device: Device) => void
  loaded: boolean
  // For the caller's own create/delete, so the sidebar does not wait for the
  // push. The push still arrives and is merged by `seq`.
  upsert: (session: AgentInfo) => void
  drop: (id: string) => void
  // Full-text search of every transcript, over this channel. A newer call makes
  // the server kill the one before it, which then never answers.
  search: (q: string) => Promise<SearchHit[]>
}

/**
 * The session list, pushed over the `agents` channel instead of polled.
 *
 * The join reply is the whole list, and phoenix.js fires the join's "ok" again
 * on every rejoin — so a reconnect replaces the list wholesale and nothing
 * missed while offline needs replaying. Between joins, each session pushes its
 * summary whenever its header changes.
 *
 * A summary can arrive older than the copy we hold (the server subscribes
 * before it reads the list), so the higher `seq` wins.
 *
 * `watching` goes the other way: which sessions this device is showing, for a
 * device with notifications on, so the server holds back the ones for what is
 * already on screen. Sent on every join too, as the server forgets it with the
 * channel.
 */
export function useLobby(enabled: boolean, watching: Watching | null = null): Lobby {
  const [byId, setById] = useState<Map<string, AgentInfo>>(new Map())
  const [loaded, setLoaded] = useState(false)
  const [devices, setDevices] = useState<Map<string, Device>>(new Map())
  // Always the whole list, in order: `Loom.Apps` sends it on every change.
  const [apps, setApps] = useState<AppInfo[]>([])
  const [directoryOrder, setDirectoryOrder] = useState<string[]>([])
  const joinedChannel = useRef<Channel | null>(null)
  const watchingRef = useRef(watching)
  watchingRef.current = watching

  // No `seq` to compare: a device's summary is only ever sent from the one
  // process that owns the registry, in order.
  const upsertDevice = useCallback((device: Device) => {
    setDevices((current) => new Map(current).set(device.id, device))
  }, [])

  const dropDevice = useCallback((id: string) => {
    setDevices((current) => {
      if (!current.has(id)) return current
      const next = new Map(current)
      next.delete(id)
      return next
    })
  }, [])

  const upsert = useCallback((session: AgentInfo) => {
    setById((current) => {
      const known = current.get(session.id)
      if (known && known.seq > session.seq) return current
      const next = new Map(current)
      next.set(session.id, session)
      return next
    })
  }, [])

  const drop = useCallback((id: string) => {
    setById((current) => {
      if (!current.has(id)) return current
      const next = new Map(current)
      next.delete(id)
      return next
    })
  }, [])

  useEffect(() => {
    if (!enabled) return

    let joined = false
    // Torn down before the join resolved. phoenix.js skips the leave push for a
    // channel still joining, which would leave the server side subscribed; see
    // the same dance in `useAgent`.
    let leaveWhenJoined = false

    const channel = getSocket().channel("agents")
    channel.on("session", (session: AgentInfo) => {
      upsert(session)
      emit("session", session)
    })
    channel.on("removed", ({ id }: { id: string }) => drop(id))
    channel.on("node", upsertDevice)
    channel.on("node_removed", ({ id }: { id: string }) => dropDevice(id))
    channel.on("apps", ({ apps }: { apps: AppInfo[] }) => {
      setApps(apps)
      appsArrived(apps)
    })
    channel.on("directory_order", ({ order }: { order: string[] }) => setDirectoryOrder(order))

    channel
      .join()
      .receive("ok", (reply: { sessions: AgentInfo[]; nodes: Device[]; apps: AppInfo[]; directory_order: string[] }) => {
        const { sessions, nodes, apps } = reply
        joined = true
        if (leaveWhenJoined) {
          channel.leave()
          return
        }
        joinedChannel.current = channel
        if (watchingRef.current) channel.push("watching", watchingRef.current)
        setById(new Map(sessions.map((s) => [s.id, s])))
        setDevices(new Map((nodes ?? []).map((d) => [d.id, d])))
        setApps(apps ?? [])
        appsArrived(apps ?? [])
        setDirectoryOrder(reply.directory_order ?? [])
        setLoaded(true)
      })
      // Nothing to show either way; an empty list beats "connecting…" forever.
      .receive("error", () => setLoaded(true))

    return () => {
      joinedChannel.current = null
      if (joined) channel.leave()
      else leaveWhenJoined = true
    }
  }, [enabled, upsert, drop, upsertDevice, dropDevice])

  const endpoint = watching?.endpoint
  // A fresh array each render; compared by what is in it.
  const shown = watching?.sessions.join(" ") ?? ""
  useEffect(() => {
    if (endpoint) joinedChannel.current?.push("watching", { endpoint, sessions: shown ? shown.split(" ") : [] })
  }, [endpoint, shown])

  const search = useCallback(
    (q: string) =>
      new Promise<SearchHit[]>((resolve, reject) => {
        const channel = joinedChannel.current
        if (!channel) return reject(new Error("not connected"))
        channel
          .push("search", { q })
          .receive("ok", ({ hits }: { hits: SearchHit[] }) => resolve(hits))
          .receive("error", ({ reason }: { reason: string }) => reject(new Error(reason)))
          .receive("timeout", () => reject(new Error("timeout")))
      }),
    [],
  )

  const orderDirectories = useCallback((order: string[]) => {
    setDirectoryOrder(order)
    joinedChannel.current?.push("directory_order", { order })
  }, [])

  // Most recently active first, so the conversation you are in stays on top.
  const sessions = useMemo(
    () => [...byId.values()].sort((a, b) => lastActive(b) - lastActive(a)),
    [byId],
  )
  const deviceList = useMemo(
    () => [...devices.values()].sort((a, b) => a.created_at.localeCompare(b.created_at)),
    [devices],
  )
  return {
    sessions,
    devices: deviceList,
    apps,
    directoryOrder,
    orderDirectories,
    upsertDevice,
    loaded,
    upsert,
    drop,
    search,
  }
}

export const lastActive = (s: AgentInfo) => s.last_active_at ?? s.created_at
