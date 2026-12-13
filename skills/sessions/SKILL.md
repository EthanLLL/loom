---
name: sessions
description: Run work in parallel as new Loom sessions the user can watch in the sidebar — start one per task, hand each a prompt, check on them and collect their answers. Use when the user asks for parallel work ("并行", "同时跑", "开几个会话", "分头", "in parallel", "spawn sessions"), instead of background agents or background shell tasks.
---

# sessions: parallel work as Loom sessions

Default to working in the foreground. When the user asks for parallel work, start
new Loom sessions rather than background agents: they show up in the sidebar,
the user can read and steer them, and they survive this process. A background
agent or shell task does not — Loom releases an idle backend a few minutes after
its last turn, and anything it was waiting on is lost.

The exception is a short subagent job run in the foreground, such as
transcribing a batch of images (Loom's instructions say how): it finishes
within the turn, so nothing is left waiting.

## Calling it

```sh
B="$(dirname "$LOOM_ENV_FILE")/_build/prod/rel/loom/bin/loom"
$B rpc "$(cat <<'EOF'
IO.inspect(Loom.Agent.new_session("Short title", ~S"""
The task, written to stand on its own.
""", backend: :claude_code))                                # {:ok, "a_…"}
EOF
)"
$B rpc 'IO.inspect(Loom.Agent.info("a_xxx").status)'       # :idle, :starting or :running
$B rpc '{:ok, %{events: ev}} = Loom.Agent.attach("a_xxx")
IO.puts(ev |> Enum.filter(&(&1.kind == :assistant_text)) |> List.last() |> then(& &1.payload.text))'   # last reply
```

- `backend:` is `:claude_code`, `:codex`, `:kiro` or `:antigravity`, fixed for
  the session's life. `model:` picks the model for the first turn (an id from
  `Loom.Agent.models(backend)`, e.g. `"fable"`); leave it out for the default.
  Use `new_session`, not `start_session` + `submit`: `start_session` ignores
  `model:`, so the first turn would run on the default.
- The new session knows nothing of this conversation: put the goal, inputs,
  paths, constraints and what "done" means in the prompt, and say where to
  write results (a file both can read beats parsing replies).
- Tell the user the titles you started. Each new session costs a fresh context
  (~20k tokens before it does anything), so start as many as the work needs.
- To wait for them, don't poll in a loop: check once when the user asks, or
  schedule a check-in on this session with the `cron` skill. A turn stays
  running until every command it started has ended, so a wait loop that never
  ends keeps your session busy until the user stops it.
- `Loom.Agent.delete_session(id)` discards one and its history; only when the
  user asks.

## Memory budget

Every running session is its own backend process on this host, and a host
that runs out of memory starts killing processes: Caddy and the apps, the
tunnel's connection, sessions mid-task. Before starting several, read
`free -m` and budget against "available", keeping about 1 GB for Loom and
the system. Measured peaks for one session on a small task:

| backend | per session |
|---|---|
| `:claude_code` | ~400 MB (the CLI ~250 MB, plus its MCP servers) |
| `:kiro` | ~500 MB |
| `:antigravity` | ~270 MB, plus ~35× the size of every audio or image file it reads, kept until the session ends |
| `:codex` | ~100 MB (one app-server shared by all Codex sessions) |

Files read into an agy session add up: 98 wav clips (41 MB) take one session
towards 1.6 GB. Hand each session fewer files, or compressed ones (m4a, mp3,
jpg; the model bills audio by duration, not bytes), and start no more at
once than the budget allows; start the rest as earlier ones finish.

## Not for apps

This is for an agent splitting its work across sessions. An app that wants
AI calls a model itself first (see the `apps` skill, "Using a model").
`Loom.Agent.submit` into an existing session sends that session's whole
context with every turn, and re-bills all of it after a pause. If an app has
to use it anyway, tell the user what it will cost per call and how often it
will fire, and get their agreement first.
