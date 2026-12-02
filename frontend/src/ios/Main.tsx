import { useEffect, useRef, useState } from "react"
import {
  checkAuth,
  createAgent,
  deleteAgent,
  getToken,
  listProfiles,
  moveAgent,
  onUnauthorized,
  renameAgent,
  saveAppPushToken,
  type AgentBackend,
  type Profile,
} from "../api"
import { Chat } from "../Chat"
import { NativeComposer } from "./Composer"
import { filed } from "../directories"
import { Login } from "../Login"
import { obj, post, str, useNativeAction, usePost } from "../native"
import { useVisible } from "../push"
import { dropSocket } from "../socket"
import { useLobby } from "../useLobby"
import { useNativeSettings } from "./Settings"
import { NativeTerminals } from "./Terminals"

const ACTIVE_KEY = "loom_native_session"
const BACKENDS: AgentBackend[] = ["claude_code", "codex", "kiro", "antigravity"]

/**
 * The iOS app's main web view (native.ts): one conversation, chosen by the
 * app, and the lobby the app's session list is drawn from. Everything else on
 * screen is the app's: sign-in (it stores the token here and reloads),
 * Settings (./Settings.tsx) and search, where the app filters the titles
 * itself and asks here for what was said.
 */
export function NativeMain() {
  const [authed, setAuthed] = useState(!!getToken())
  const [activeId, setActiveId] = useState<string | null>(() => localStorage.getItem(ACTIVE_KEY))
  // The app's notifications (APNs): the endpoint the server knows this
  // device by, so it holds back the one for the conversation on screen.
  const [endpoint, setEndpoint] = useState<string | null>(null)
  const visible = useVisible()
  const { sessions, devices, apps, directoryOrder, orderDirectories, upsertDevice, loaded, upsert, drop, search } =
    useLobby(authed, endpoint ? { endpoint, session: visible ? activeId : null } : null)

  useEffect(() => {
    onUnauthorized(() => {
      dropSocket()
      setAuthed(false)
    })
    void checkAuth()
  }, [])

  // On a session that is there: the one last open, else the newest, and
  // away from one deleted here or on another device.
  useEffect(() => {
    if (!loaded) return
    setActiveId((current) =>
      current && sessions.some((s) => s.id === current) ? current : (sessions[0]?.id ?? null),
    )
  }, [loaded, sessions])
  useEffect(() => {
    if (activeId) localStorage.setItem(ACTIVE_KEY, activeId)
  }, [activeId])

  usePost({ auth: authed && loaded })
  // The app covers the page with its own connecting screen until it is
  // signed in, and with its own sign-in screen when asked for one. The page's
  // sign-in below is for app builds from before that.
  usePost({ signIn: !authed })
  useNativeSettings(devices, upsertDevice, authed && loaded)
  usePost(
    {
      lobby: {
        active: activeId,
        directories: filed(sessions, directoryOrder),
        // Newest first, as useLobby keeps them.
        sessions: sessions.map((s) => ({
          id: s.id,
          title: s.title ?? s.id,
          backend: s.backend,
          status: s.status,
          directory: s.directory ?? "",
          // To the minute, which is all the list shows: a turn's every
          // message would otherwise redraw the app's whole list.
          active: Math.floor((s.last_active_at ?? s.created_at) / 60_000) * 60_000,
          queued: s.queued,
          unread: s.unread === true,
        })),
        apps,
      },
    },
    authed && loaded,
  )

  useNativeAction("select", (id) => setActiveId(str(id)))
  // A search hit picked in the app: its session, scrolled to the message.
  const [focus, setFocus] = useState<{ sessionId: string; seq: number; at: number } | null>(null)
  useNativeAction("focus", (value) => {
    const { session, seq } = obj(value)
    if (typeof seq !== "number") return
    setActiveId(str(session))
    setFocus({ sessionId: str(session), seq, at: Date.now() })
  })
  // Whether the conversation is on screen rather than under the app's list
  // or one of its pages. Builds from before it say nothing: always.
  const [looking, setLooking] = useState(true)
  useNativeAction("looking", (value) => setLooking(value !== false))
  // The profiles New session offers. Files on the server, added by hand or by
  // the agent with nothing to announce them, so read again whenever the app
  // comes back to the front.
  const [profiles, setProfiles] = useState<Profile[]>([])
  useEffect(() => {
    if (authed && loaded && visible) listProfiles().then(setProfiles, () => {})
  }, [authed, loaded, visible])
  usePost({ profiles }, authed && loaded)

  // A backend, or a backend and one of its profiles.
  useNativeAction("create", async (value) => {
    const { backend, profile } = typeof value === "string" ? { backend: value } : obj(value)
    const b = str(backend) as AgentBackend
    if (!BACKENDS.includes(b)) return
    const session = await createAgent(b, profile ? str(profile) : undefined)
    upsert(session)
    setActiveId(session.id)
  })
  useNativeAction("rename", async (value) => {
    const { id, title } = obj(value)
    if (str(title).trim() !== "") upsert(await renameAgent(str(id), str(title).trim()))
  })
  useNativeAction("move", async (value) => {
    const { id, directory } = obj(value)
    upsert(await moveAgent(str(id), str(directory)))
  })
  // The directories in the order the app's list was dragged into, for every
  // device, as the sidebar's drag sends it.
  useNativeAction("order-directories", (value) => {
    if (Array.isArray(value)) orderDirectories(value.map(str))
  })
  // The app's device token, on every start once signed in: Apple can change
  // it, and the server forgets one Apple refused. `test` when the user has
  // just allowed notifications.
  useNativeAction("push-token", async (value) => {
    const { token, topic, sandbox, test } = obj(value)
    const apns = { token: str(token), topic: str(topic), sandbox: sandbox === true }
    setEndpoint((await saveAppPushToken(apns, test === true)).endpoint)
  })
  // The app asked first; the history does not come back.
  useNativeAction("delete", async (id) => {
    await deleteAgent(str(id))
    drop(str(id))
  })
  // What was said, searched on the server (Loom.Search); the newest asked
  // for is the one answered, an older answer arriving late is dropped.
  const asked = useRef("")
  useNativeAction("search", (value) => {
    const q = str(value).trim()
    asked.current = q
    if (q === "") return post({ search: { q, hits: [], error: null } })
    search(q)
      .then((hits) => asked.current === q && post({ search: { q, hits, error: null } }))
      .catch((e: Error) => asked.current === q && post({ search: { q, hits: [], error: e.message } }))
  })

  if (!authed) return <Login onSuccess={() => setAuthed(true)} />
  if (!loaded)
    return (
      <div className="flex h-dvh items-center justify-center bg-background font-sans text-muted-foreground">
        Connecting…
      </div>
    )

  const active = sessions.find((s) => s.id === activeId) ?? null

  return (
    <div className="app flex min-h-dvh flex-col bg-background font-sans text-foreground">
      {active ? (
        <Chat
          key={active.id}
          session={active}
          // The canvas is the app's other web view; it is told through here.
          onOpenCanvas={(item) => post({ canvas: { session: active.id, item } })}
          onRevealFolder={(path) => post({ reveal: { session: active.id, path } })}
          focus={focus?.sessionId === active.id ? focus : null}
          looking={looking}
          onFilesChanged={(outputs) => post({ files: { session: active.id, outputs } })}
          // No bar: the app draws its own. The composer is the app's too.
          composer={({ session, transcript, busy, attachments, send, interrupt }) => (
            <NativeComposer
              session={session}
              status={transcript.status}
              busy={busy}
              attachments={attachments}
              onSubmit={send}
              onInterrupt={interrupt}
            />
          )}
        />
      ) : (
        <div className="m-auto text-muted-foreground">No session yet.</div>
      )}
      <NativeTerminals devices={devices} />
    </div>
  )
}
