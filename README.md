<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/loom-mark-dark.svg">
    <img src="docs/media/loom-mark.svg" width="96" alt="">
  </picture>
</p>

<h1 align="center">Loom</h1>

<p align="center">
  <b>Your agent doesn't stop when you do.</b><br>
  Claude Code, Codex, Kiro and Antigravity on your server, from any browser.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT"></a>
  <img src="https://img.shields.io/badge/Elixir-Phoenix-4B275F?logo=elixir" alt="Elixir / Phoenix">
  <img src="https://img.shields.io/badge/self--hosted-single%20user-555" alt="Self-hosted, single user">
</p>

https://github.com/user-attachments/assets/98ce22ab-07c6-4d59-a75f-6b84845c73d3

A single-user, self-hosted front end for coding agents. Sessions live on your
server, not in a tab:

- **Close the lid.** The turn keeps running; a push notification says when it's done.
- **Same session, any device.** Pick it up on your phone on the train, or back at your desk; each tab replays only what it missed.
- **Take over its browser.** The agent's Chromium is yours when it hits a login or a captcha.
- **Your own machines, too.** Agents run commands and move files on your Mac, Linux box or WSL.
- **Then make it an app.** Repeated work becomes a plain program on a schedule: no model needed to use it.
- **Or make Loom your own.** An app can reach into Loom's page: a new sidebar, a skin, a panel that talks to its own server.

Under the hood: Elixir / Phoenix, one GenServer per session and per PTY,
streamed over Phoenix Channels, state on disk under `~/.loom`. The frontend is
Vite + React + xterm.js in `frontend/`. The `claude`, `codex`, `kiro-cli` and
`agy` CLIs do the work; Loom makes no model requests of its own.

## What it does

**Sessions**
- Claude Code, Codex, Kiro or Antigravity, chosen per session and fixed for its life.
  The model is switchable at any time, from the engine's own list.
- Every device sees the same session; a reconnecting tab replays only what it
  missed, and older history loads as you scroll. A message sent mid-turn joins
  the running turn.
- A finished turn you haven't seen marks its session unread, on every device.
- Attachments, and search over titles and over what was said, a hit opening
  at its message.
- Light on memory: an idle session lets its CLI go after 5 minutes.

**Desk.** Chats, canvases, terminals, the browser, apps and a Mac's screen
are windows tiled side by side, in workspaces of their own; on a phone, one
at a time.

**Canvas.** Whatever an agent writes to the session's `output/` opens beside
the chat: pages, charts, images, video, PDF, Markdown, tables. A file tree
lists every upload and output of the session. Pages run sandboxed on an opaque
origin. Slides are reveal.js decks served by Loom itself, with a PDF button.

**Terminals.** Real PTYs, on the server or on one of your devices. They
outlive the tab and can be shared by two devices.

**Apps.** How Loom is extended. You ask an agent, it writes a plain program,
and using it needs no model. An app is made of any of four parts:

| Part | What it is |
| --- | --- |
| A page | Its own page or site, opened from the Apps grid |
| A server | Its API, run by systemd (socket-activated, idle exit) |
| A job | A program on a timer |
| Plugins | Code in Loom's own page: override any component (the sidebar, the chat header, the composer…), add styles, listen to Loom's events, call the app's server |

A sidebar companion, a chat background you pick on the app's page, a skin
that makes Loom look like something else: each is an app, with no change to
Loom's code. Loom only registers apps; Caddy serves them on an origin of
their own, so they stay up while Loom restarts, and any login is the app's
own. See [docs/plugins.md](docs/plugins.md).

**Scheduled prompts.** Cron jobs that submit a prompt to a session; agents
make them, `/cron` lists them.

**Your devices (loom-node).** A small Go daemon on a Mac, Linux box or WSL
dials out to Loom, so agents can run commands and read and write files there,
and you can open terminals on it. One-line install from the Devices dialog.

**Connect.** A Mac's own screen in a window, over WebRTC: H.264 from
[loom-mac-screen](https://github.com/EthanLLL/loom-mac-screen), or macOS
Screen Sharing when that is not running. Direct when the networks allow it,
otherwise through a TURN relay or Loom itself.

**Browser.** An optional Chromium that agents drive over CDP, with logins
that persist. You take it over for logins and captchas.

**Sign-in.** A passkey, or the password with an authenticator code. Each
device's login is listed in Settings and revocable.

**App shell.** Installable PWA with Web Push when a turn ends; built for
phones. `rel/deploy.sh` deploys Loom from inside Loom and restarts once every
session is idle.

Agent instructions ship as skills in `skills/` (apps, browser, cron, profiles,
sessions, slides) and `node/SKILL.md` (as `loom-nodes`, when Go is present),
copied on deploy to `~/.claude/skills`, `~/.codex/skills`, `~/.kiro/skills`
and `~/.gemini/config/skills`.

## Docs

- [docs/architecture.md](docs/architecture.md): how Loom is built
- [docs/backends.md](docs/backends.md): the Claude Code, Codex, Kiro and Antigravity (both ACP) protocols, as measured
- [docs/deploy.md](docs/deploy.md): running it on a server: toolchain, `.env`, build, systemd, apps, browser, devices, updates
- [docs/plugins.md](docs/plugins.md): plugins, the part of an app that runs in Loom's own page

## Requirements

- Elixir `~> 1.17` with Erlang/OTP; Node.js (built with 24) and pnpm
- Go 1.27.2 or newer, only for the `loom-node` device binaries
- `claude`, `codex`, `kiro-cli` and/or `agy` on `PATH`, logged in (only the ones you use)
- Optional: `rg` for search; Caddy and systemd user units for apps

## Development

```sh
mix setup                  # deps.get and the frontend's pnpm install

mix phx.server             # backend on :4000
cd frontend && pnpm dev    # frontend on :5173, proxies /api, /socket and the other backend paths
```

Open http://localhost:5173. The password is `LOOM_PASSWORD` (`loom` in dev).

| Command | |
| --- | --- |
| `mix test` | Backend tests |
| `mix precommit` | Compile with warnings as errors, format, test |
| `cd frontend && pnpm build` | Type-check and build |
| `cd frontend && pnpm lint` | Lint (oxlint) |
| `cd frontend && pnpm md:check` | Markdown renderer cases |
| `cd frontend && pnpm transcript …` | Record / replay a live agent stream (see `frontend/tools/transcript.mjs`) |
| `make -C node test` | loom-node tests |

## Contributors

<a href="https://github.com/EthanLLL/loom/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=EthanLLL/loom" alt="Contributors">
</a>

Demo video by [@ensean](https://github.com/ensean).

## Built with Claude Code, inside Loom

Loom is written by [Claude Code](https://claude.com/claude-code) running in a
Loom session: nearly every commit is co-authored by Claude, and each new
version is deployed from inside the Loom it replaces (`rel/deploy.sh`).

## Thanks, Elixir and Phoenix

I had pictured Loom for a long time, because on the BEAM its shape is simple:
a process per session, PubSub to every device, a supervisor for whatever
crashes. [Elixir](https://elixir-lang.org) and
[Phoenix](https://www.phoenixframework.org) made it a design worth building;
Claude Code made the first version a week's work. Thank you to José Valim and
everyone behind them.

## License

[MIT](LICENSE)
