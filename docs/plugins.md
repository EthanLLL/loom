# Plugins

A plugin is a file in an app's `web/loom-plugins/`, such as
`web/loom-plugins/10-bg.js`: code that runs in the browser's Loom itself,
not in the app's own page. It can replace or wrap any component
of the UI, listen to what the server pushes, add styles, and put anything it
likes on the page. Loom has a single user, and an app's server can do anything
on the host already, so a plugin gets the whole page: there is no sandbox and
no permission to ask for.

Plugins are for the **browser** only. The iOS app's pages load none; its look
is native and changes there are features of the app.

## Writing one

```js
// ~/.loom/apps/<name>/web/loom-plugins/main.js
export function activate(api) {
  const h = api.React.createElement

  // Wrap a component: render the original, plus something of your own.
  api.override("ChatHeader", ({ Original, ...props }) =>
    h("div", { style: { display: "contents" } }, h(Original, props), h(MyBell)))

  // Or replace it outright, ignoring Original.
  api.override("ClaudeCode", ({ state }) =>
    h("img", { src: api.asset(state === "working" ? "run.webp" : "idle.webp"), width: 16, height: 16 }))

  api.css(`[data-slot="sidebar"] { background: url(${api.asset("bg.webp")}) center / cover; }`)

  api.on("session", (s) => { /* a session's summary changed */ })
}
```

The browser runs it from its **next reload**: every page load asks Loom for
the plugins as they are on disk, so there is nothing to `put` or restart.
The app must be registered (the `apps` skill).

**One file or several.** One file may override as much as it likes. Split a
feature into a file of its own when it should be switched on and off by
itself: each file is a plugin, with its own row and switch in Settings →
Plugins, and its own failures.

- Only `web/loom-plugins/*.js` itself counts, by name order (`10-bg.js`,
  `20-icon.js`); the row's name drops the `10-`. A file with another suffix,
  a hidden one, or one in a subdirectory is not a plugin.
- So **an app switches one of its plugins off** for every device by renaming
  it (`20-icon.js.off`) or moving it into a subdirectory (`loom-plugins/off/`),
  and back on by undoing that. A switch in the app's own page can do it
  through its server. Settings → Plugins is a switch for one device only.

Each file is one ES module, imported from Loom's own origin. It is a copy,
so relative `import`s of other files do not work. Bundle everything into
one file, and fetch images and data through `api.asset(path)`, which
points into the app's `web/` on the apps' origin. **Never bundle React**: use
`api.React`. A second React breaks hooks in everything it renders. With JSX:

```js
// src/plugin.jsx; esbuild src/plugin.jsx --bundle --format=esm
//   --jsx-factory=React.createElement --jsx-fragment=React.Fragment
//   --outfile=web/loom-plugins/main.js
let React
export function activate(api) {
  React = api.React
  api.override("NewChat", ({ Original, ...props }) => <><Original {...props} /><span>✨</span></>)
}
```

JSX compiles to `React.createElement` calls that run when rendering, by
which time `React` is set.

## The API

`activate(api)` runs once, before the UI loads. It may return a promise; Loom
waits up to 4 seconds for each plugin to load and activate, then goes on
without it.

| | |
|---|---|
| `api.app` | `{ name, title, url }` of the plugin's app |
| `api.plugin` | `{ id, name }`: `id` is `<app>/<file without .js>` |
| `api.React` | Loom's React |
| `api.ReactDOM` | `{ createRoot, createPortal }`, for something of your own outside Loom's tree |
| `api.override(name, render)` | replace the component `name`; only while `activate` runs |
| `api.on(type, fn)` | listen to the server; returns the unsubscribe |
| `api.css(text)` | add a stylesheet; returns its removal |
| `api.asset(path)` | the URL of `web/<path>` on the apps' origin |

### Overriding a component

`render` is a component. It gets the original's props plus `Original`, the
component it replaces, which it may render, wrap, render with other props,
or not render at all. It can use hooks.

- **Names** are the components' function names in `frontend/src` (not in
  `ios/`); shadcn's primitives in `components/ui/` are `ui.<Name>`, such as
  `ui.Button`. React's devtools show the same names. To list them:

  ```sh
  rg -o --no-filename '^(export )?(default )?function [A-Z]\w*' \
    "$(dirname "$LOOM_ENV_FILE")/frontend/src" -g '*.tsx' -g '!ios/**' | sed 's/.* //' | sort
  ```

  A name that matches no component is reported in the browser's console.
- **Props** are whatever the component takes today: read its source. They
  are not a stable contract; see "When Loom changes" below.
- **Several plugins** may override one component. They stack in the Apps
  grid's order, and an app's files in name order: the first plugin's
  override is innermost, and the next one's `Original` is it.
- **A throw** while rendering an override falls back to its `Original`, in
  that place on the page, until the next reload. Settings → Plugins shows
  which plugin failed where, and the error is in the console.

Overriding is free for everything a plugin does not touch: an untouched
component is the original itself. So override as much as you need, but
remember the override of a component in a long list (`Item`, `SessionRow`)
runs for every row.

### Events

| `type` | payload | when |
|---|---|---|
| `session` | a session's summary (`AgentInfo` in `frontend/src/api.ts`) | its title, status, unread… changed; every session |
| `event` | `{ session, event }` (`AgentEvent` in `frontend/src/agent.ts`) | an event of a session **open in a window**: a message, a tool call, a turn's end |
| `apps` | the Apps list | on join and on every change |

A listener that throws is reported in the console and kept.

### Outside the components

The page is yours: add elements to `document.body` (a fixed overlay, a
character walking along the bottom), or render a tree of your own with
`api.ReactDOM.createRoot`. Do not remove or move React's own nodes; hide them
with CSS instead. `data-slot` attributes (shadcn's) are steady hooks for CSS.

## Talking to the app's server

A plugin is often the visible half of an app whose server holds the data and
the logic. The plugin runs on Loom's origin and the server on the apps'
origin, so every call is cross-origin:

```js
const r = await fetch(new URL("api/state", api.app.url), { credentials: "include" })
```

`api.app.url` is a convenience; a hardcoded address works as well, and so
does any other API on the internet that allows it.

- **CORS** is the server's to handle: answer the `OPTIONS` preflight and set
  `Access-Control-Allow-Origin` to Loom's address (hardcoded is fine),
  `Access-Control-Allow-Credentials: true` when cookies go along.
- **Login.** The server checks its own login, as for its page: the user
  signs in on the app's page, and that cookie, on the apps' origin, is what a
  plugin's request carries. Loom's own login (a bearer token in Loom's page)
  never reaches the app. The cookie goes with `credentials: "include"` when Loom and the apps' origin are one
  site (`loom.example.com` and `apps.example.com`, or two ports of
  `localhost`), which is the usual setup. A user not signed in gets a 401:
  show a link to `api.app.url`, the app's page, where they sign in.
- **Push.** A WebSocket is not subject to CORS; `EventSource` takes
  `{ withCredentials: true }` and follows it.
- The plugin and the app's page are on different origins and share no
  storage; what both need is on the server.

## When something breaks

- `?safe=1` in Loom's address loads no plugins, for a page a plugin has
  broken.
- Settings → Plugins turns a plugin off on this device, shows what each did
  at this load and what failed.
- A plugin added, changed or turned on shows "Runs from the next reload".

## When Loom changes

Component names and props are Loom's internals, and they change. Plugins are
kept working the way a monorepo keeps its callers working: whoever changes a
component in `frontend/src` greps the plugins on this host,

```sh
rg -l '<ComponentName>' ~/.loom/apps/*/web/loom-plugins ~/.loom/apps/*/src 2>/dev/null
```

and fixes them in the same change. A Loom that is someone else's (another
person's machine) has plugins that are theirs: check them before deploying
there, and tell them what will break rather than editing their apps.

New and changed plugin interfaces are listed below, newest first, so an agent
writing a plugin can see what exists.

## Changes

- **2026-12-17**: "Talking to the app's server" (CORS, login, push); no
  interface change.
- **2026-12-17**: an app's plugins are its `web/loom-plugins/*.js` (not
  `plugins/`, which a site's own scripts may be in), one plugin
  per file, read from disk at every page load (no `put`); renaming or moving
  one switches it off. `api.plugin`. `web/loom-plugin.js` is gone.
- **2026-12-17**: plugins. `web/loom-plugin.js` with `activate(api)`;
  `override`, `on` (`session`, `event`, `apps`), `css`, `asset`, `React`,
  `ReactDOM`; every component overridable by name; `?safe=1`; Settings →
  Plugins.
