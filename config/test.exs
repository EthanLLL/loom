import Config

config :loom, :password, "test-password"

# Each test owns its session data under a temp dir, so the boot-time restore
# would only race with that. Tests that exercise restore drive it directly.
config :loom, :restore_agents, false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :loom, LoomWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "VzA3sG+8Akz5Fqb3nrSRbR1nYdOqxDUe+C0WVeltx5CWLkUBeHm4nY8EcosHe6pv",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# No real `codex app-server`: the suite drives the JSON-RPC protocol directly,
# and spawning one would make every run slow and dependent on a working login.
config :loom, :codex_server, false

# Nor a model list fetched at boot: that would run the real Kiro and agy CLIs.
# Tests that switch models call `Loom.Agent.Models.refresh/0` on their stub.
config :loom, :fetch_models, false

# Never the real `~/.loom/cron.json`: a test run must not fire, or rewrite, the
# user's jobs.
config :loom, Loom.Cron, path: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/cron.json")

# Nor the real directory order.
config :loom, Loom.Agent.DirectoryOrder,
  path: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/directories.json")

# Nor the real Kiro agents directory or settings.
config :loom, Loom.Agent,
  kiro_agents_dir: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/kiro-agents"),
  kiro_settings_file: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/kiro-cli.json")

# Nor the real device registry and CLI key.
config :loom, Loom.Push, path: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/push.json")
config :loom, Loom.Auth, path: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/auth.json")
config :loom, Loom.Nodes, dir: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}")
config :loom, LoomWeb.NodeController, await_ms: 200
config :loom, Loom.Terminal.Session, open_timeout: 300

# Nor the real apps, and never systemd.
config :loom, Loom.Apps,
  origin: "https://apps.test",
  path: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/apps.json"),
  root: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/apps"),
  units: Path.join(System.tmp_dir!(), "loom-test-#{System.pid()}/units"),
  systemd: false
