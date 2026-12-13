defmodule Loom.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      LoomWeb.Telemetry,
      {Phoenix.PubSub, name: Loom.PubSub},
      {Registry, keys: :unique, name: Loom.Terminal.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: Loom.Terminal.SessionSupervisor},
      Loom.Terminal.Layout,
      # Agent sessions: one GenServer each, plus a shared pool for the tasks
      # they spawn (model requests and tool runs). The tasks live under their
      # own supervisor rather than linked to the session, so a tool that
      # crashes cannot take the conversation down with it.
      {Registry, keys: :unique, name: Loom.Agent.Registry},
      {Task.Supervisor, name: Loom.Agent.TaskSupervisor},
      # Owns the one shared `codex app-server` for the whole node and keeps it
      # running. It respawns the OS process itself, with backoff, rather than
      # dying and being restarted here — a `codex` that fails immediately
      # (missing binary, expired login) would otherwise crash-loop and take the
      # application down with it. Disabled under test, where the protocol is
      # driven directly.
      {Loom.Agent.Codex.Server, spawn: Application.get_env(:loom, :codex_server, true)},
      # What each backend and profile can switch to, fetched in the
      # background. After the Codex server, which answers Codex's list.
      {Loom.Agent.Models, enabled: Application.get_env(:loom, :fetch_models, true)},
      # The sessions and what brings them back, `rest_for_one`: if the session
      # supervisor ever gives up, it is restarted with the bootstrap after it,
      # so the sessions come back from disk rather than the list staying empty
      # until loom restarts. The bootstrap is disabled under test so suites
      # start from a clean slate.
      %{
        id: Loom.Agent.Sessions,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [
             [
               # Sessions are `restart: :transient`, so a crashed one is restarted and
               # resumes from disk. The default intensity (3 restarts / 5s) applies to
               # the supervisor as a whole, which means a few unrelated sessions
               # crashing close together would take this supervisor — and therefore
               # *every* live session — down with them. Raised so one bad session
               # cannot cascade; a session that crashes in a tight loop still
               # eventually trips it, which is the intended backstop.
               {DynamicSupervisor,
                strategy: :one_for_one,
                name: Loom.Agent.SessionSupervisor,
                max_restarts: 20,
                max_seconds: 5},
               {Loom.Agent.Bootstrap, enabled: Application.get_env(:loom, :restore_agents, true)}
             ],
             [strategy: :rest_for_one, name: Loom.Agent.Sessions]
           ]}
      },
      # Scheduled prompts. After the bootstrap, so a job due at boot finds its
      # session already restored.
      Loom.Cron,
      # The order the user dragged the sidebar's directories into.
      Loom.Agent.DirectoryOrder,
      # The user's own machines that agents can run commands on.
      Loom.Nodes,
      # The apps registry; rewrites their systemd units and Caddy's config at boot.
      Loom.Apps,
      # Notifications on the user's devices when a turn ends.
      Loom.Push,
      # Short-lived TURN credentials for Connect, when a relay is configured.
      Loom.Turn,
      # Passkeys, the authenticator, and which devices are signed in.
      Loom.Auth,
      # Restarts the node once every session is idle, on request. See its doc.
      Loom.Restarter,
      # Start to serve requests, typically the last entry
      LoomWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Loom.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    LoomWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
