import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/loom start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :loom, LoomWeb.Endpoint, server: true
end

config :loom, LoomWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# Everything loom owns on disk — session headers, transcripts, and the files a
# user attached — lives here. Under the user's home rather than the release,
# because a deploy replaces `priv/`.
config :loom, :home, System.get_env("LOOM_HOME") || Path.expand("~/.loom")

# Minutes a session keeps its Claude Code, Kiro or Antigravity process after
# its last turn. A cold start is ~4 s; a warm process is 270–500 MB, more as it
# ages.
idle_release_minutes =
  case Integer.parse(System.get_env("LOOM_IDLE_RELEASE_MINUTES", "5")) do
    {n, ""} when n > 0 -> n
    _ -> raise "LOOM_IDLE_RELEASE_MINUTES is not a whole number of minutes above 0"
  end

# Agent sessions run Claude Code, Codex, Kiro or Antigravity as a child process; loom runs no
# model requests of its own, so there is no API key or region here. The CLIs
# must be on PATH and already logged in — they decide which model and which
# credentials to use. Applies to every environment.
config :loom, Loom.Agent,
  # Override only to pin a specific binary (an absolute path, a wrapper).
  claude_cli: System.get_env("LOOM_CLAUDE_CLI") || "claude",
  codex_cli: System.get_env("LOOM_CODEX_CLI") || "codex",
  kiro_cli: System.get_env("LOOM_KIRO_CLI") || "kiro-cli",
  # Put first in Kiro's model list, e.g. claude-opus-5.5; unset, Kiro's
  # `default_model` stays first.
  kiro_model: System.get_env("LOOM_KIRO_MODEL"),
  agy_cli: System.get_env("LOOM_AGY_CLI") || "agy",
  # The same for Antigravity, an id `agy models` lists (e.g.
  # gemini-4-neon-high); unset, agy's own first.
  agy_model: System.get_env("LOOM_AGY_MODEL"),
  # Working directory for new sessions. Sessions have no project root of their
  # own: which project is being worked on is a fact in the conversation, and
  # the model composes absolute paths from it.
  workspace: System.get_env("LOOM_WORKSPACE"),
  idle_release_ms: :timer.minutes(idle_release_minutes)

# Notifications for an iPhone app of one's own, through Apple (Loom.Push.APNs):
# the team's APNs key (a .p8 from the developer account; a file, as it is a
# private key), its id, and the team's. Unset, only Web Push is offered.
# Not under test, which must not reach Apple or AWS with a real key whatever
# the shell it runs in has set (tests configure their own).
if config_env() != :test do
  config :loom, Loom.Push.APNs,
    key_file: System.get_env("LOOM_APNS_KEY_FILE"),
    key_id: System.get_env("LOOM_APNS_KEY_ID"),
    team_id: System.get_env("LOOM_APNS_TEAM_ID")
end

# A TURN relay for Connect lines no direct path is found for (Loom.Turn):
# Kinesis Video Streams' TURN, through the signaling channel with this ARN,
# with the credentials of this AWS profile (or the AWS_* variables). Unset,
# such a line goes round by Loom.
if config_env() != :test do
  config :loom, Loom.Turn,
    kvs_channel: System.get_env("LOOM_TURN_KVS_CHANNEL"),
    aws_profile: System.get_env("LOOM_TURN_AWS_PROFILE")
end

# The same app's id (`<team id>.<bundle id>`), named in
# /.well-known/apple-app-site-association so it may use this Loom's passkeys
# and saved password for its own sign-in screen. Comma-separated for more
# than one; unset, the file is not served.
config :loom,
  ios_apps:
    System.get_env("LOOM_IOS_APP_ID", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)

# Parses `LOOM_BIND`, defaulting to loopback. A hostname is not accepted: a
# typo there would silently fall back to all interfaces in most parsers, which
# is the one mistake that must not be easy to make.
bind_address = fn
  nil ->
    {127, 0, 0, 1}

  value ->
    case value |> String.trim() |> to_charlist() |> :inet.parse_address() do
      {:ok, ip} -> ip
      {:error, _} -> raise "LOOM_BIND is not an IP address: #{inspect(value)}"
    end
end

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # Only used for generated absolute URLs, of which loom has none — it is the
  # hostname the proxy serves, recorded for completeness.
  host = System.get_env("PHX_HOST") || "localhost"

  config :loom,
         :password,
         System.get_env("LOOM_PASSWORD") ||
           raise("environment variable LOOM_PASSWORD is missing.")

  config :loom, LoomWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Loopback only: whatever fronts Loom runs on the same host, so nothing
      # has to listen on a public interface. Overridable for the case where it
      # runs elsewhere — but then whatever can reach that port has an
      # unsandboxed agent behind one password, so narrow the ingress to that
      # host.
      ip: bind_address.(System.get_env("LOOM_BIND")),
      port: String.to_integer(System.get_env("PORT", "4000"))
    ],
    # The request arrives proxied, with the edge's own Host/Origin, so neither
    # matches our configured host. Both checks are off deliberately:
    #
    #   check_origin: false  — accept the proxied Origin
    #   no force_ssl         — TLS ends at the proxy; the last hop is plain
    #                          HTTP over loopback, and redirecting to https
    #                          here would loop forever
    #
    # Auth does not depend on either: every API route checks the bearer token
    # and the socket checks it in `connect/2`.
    check_origin: false,
    secret_key_base: secret_key_base

  # The apps' own origin, served by Caddy (`Loom.Apps`): the public URL the
  # proxy serves, e.g. https://apps.example.com, and the loopback port
  # it points at. Unset, it is http://localhost:<port>: apps work on this
  # machine only.
  apps_port = String.to_integer(System.get_env("LOOM_APPS_PORT", "5000"))
  apps_url = System.get_env("LOOM_APPS_URL", "http://localhost:#{apps_port}")

  config :loom, Loom.Apps,
    origin: String.trim_trailing(apps_url, "/"),
    listen: "#{System.get_env("LOOM_BIND", "127.0.0.1")}:#{apps_port}"

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :loom, LoomWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :loom, LoomWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
