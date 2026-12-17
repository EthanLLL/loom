defmodule LoomWeb.Router do
  use LoomWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :browser do
    plug :accepts, ["html"]
  end

  pipeline :authed_api do
    plug :accepts, ["json"]
    plug LoomWeb.Plugs.RequireAuth

    # Uploads, only once the token checks out (see the endpoint). The limit is
    # per request and covers a whole drop of files; `Loom.Agent.Files`
    # enforces the real per-file cap and reports it properly, while exceeding
    # this one is a bare 413 from Plug.
    plug Plug.Parsers, parsers: [{:multipart, length: 120_000_000}], pass: ["*/*"]
  end

  scope "/api", LoomWeb do
    pipe_through :api

    post "/login", AuthController, :login
    get "/auth/options", AuthController, :options
    post "/auth/passkey/challenge", AuthController, :login_challenge
    post "/auth/passkey/login", AuthController, :passkey_login
  end

  scope "/api", LoomWeb do
    pipe_through :authed_api

    get "/sessions", SessionController, :index
    post "/sessions", SessionController, :create
    delete "/sessions/:id", SessionController, :delete

    get "/agents", AgentSessionController, :index
    post "/agents", AgentSessionController, :create
    get "/profiles", AgentSessionController, :profiles
    get "/models", AgentSessionController, :models
    patch "/agents/:id", AgentSessionController, :update
    delete "/agents/:id", AgentSessionController, :delete
    post "/agents/:id/submit", AgentSessionController, :submit
    post "/directories/move", AgentSessionController, :move_directory
    post "/quick-ask", QuickAskController, :create
    get "/quick-ask/settings", QuickAskController, :show
    put "/quick-ask/settings", QuickAskController, :update

    post "/agents/:id/files", AgentFileController, :create
    get "/agents/:id/files/:name", AgentFileController, :show
    patch "/agents/:id/files/:name", AgentFileController, :update
    delete "/agents/:id/files/:name", AgentFileController, :delete
    get "/agents/:id/output/*path", AgentOutputController, :show
    patch "/agents/:id/output/*path", AgentOutputController, :update
    delete "/agents/:id/output/*path", AgentOutputController, :delete
    get "/agents/:id/zip/*path", AgentOutputController, :zip
    get "/agents/:id/tree", AgentOutputController, :tree
    post "/agents/:id/canvas", CanvasController, :token

    get "/plugins", AppPluginController, :index

    get "/layout", LayoutController, :show
    put "/layout", LayoutController, :update

    get "/devices", DevicesController, :index
    get "/devices/ice", DevicesController, :ice
    post "/devices", DevicesController, :create
    patch "/devices/:id", DevicesController, :update
    delete "/devices/:id", DevicesController, :delete
    post "/devices/:id/install", DevicesController, :install
    post "/devices/:id/rtc", DevicesController, :rtc

    get "/auth", AuthController, :show
    post "/auth/passkeys/challenge", AuthController, :register_challenge
    post "/auth/passkeys", AuthController, :register
    delete "/auth/passkeys/:id", AuthController, :delete_passkey
    post "/auth/totp", AuthController, :totp_begin
    post "/auth/totp/confirm", AuthController, :totp_confirm
    delete "/auth/totp", AuthController, :totp_remove
    delete "/auth/logins/:id", AuthController, :revoke

    get "/push", PushController, :show
    post "/push/subscriptions", PushController, :create
    delete "/push/subscriptions", PushController, :delete
  end

  # The `loom-node` CLI on this host, relaying to a device. Not the browser's
  # token: a key only this user can read, and never anything that came through
  # Cloudflare. See `LoomWeb.Plugs.NodeCliAuth`.
  pipeline :node_cli do
    plug LoomWeb.Plugs.NodeCliAuth
  end

  scope "/api/node", LoomWeb do
    pipe_through :node_cli

    get "/list", NodeController, :list
    post "/exec", NodeController, :exec
    get "/read", NodeController, :read
    post "/write", NodeController, :write
  end

  # A device joining: the install script (its one-time code is the credential)
  # and the binary it downloads. See `LoomWeb.NodeInstallController`.
  scope "/node", LoomWeb do
    get "/install/:code", NodeInstallController, :script
    get "/download/:target", NodeInstallController, :download
  end

  # The user taking over loom's browser; see `LoomWeb.VncSocket`. Checks the
  # token itself, as a WebSocket can't carry the header `RequireAuth` reads.
  scope "/browser", LoomWeb do
    get "/vnc", BrowserController, :vnc
  end

  # A port on a device, relayed; see `LoomWeb.DevicePortSocket`. The same.
  scope "/devices", LoomWeb do
    get "/:id/port/:port", DevicesController, :port
  end

  # The UI itself. Last so it can never shadow an API route, and only `/` —
  # see `LoomWeb.SpaController`. Unauthenticated on purpose: the app shell is
  # a login form until the user signs in, and every route that touches a
  # session is behind `RequireAuth` or the socket's token check.
  # No bearer token and no `accepts`: an iframe asks for whatever the page
  # references. The signed path is the credential; see `CanvasController`.
  scope "/canvas", LoomWeb do
    get "/:id/:token", CanvasController, :show
    get "/:id/:token/*path", CanvasController, :show
  end

  # The same signed token, for what the user attached rather than what the
  # agent wrote: a separate prefix, since any name could be a directory in
  # `output/`.
  scope "/canvas-files", LoomWeb do
    get "/:id/:token/:name", CanvasController, :attachment
  end

  # The Apps grid's icons, Loom's own copies; see `LoomWeb.AppIconController`.
  scope "/app-icons", LoomWeb do
    get "/:name/:file", AppIconController, :show
  end

  # Apps' plugins for the browser's Loom; see `LoomWeb.AppPluginController`.
  scope "/app-plugins", LoomWeb do
    get "/:name/:file", AppPluginController, :show
  end

  # For Apple, about the iOS app; see `LoomWeb.WellKnownController`.
  scope "/.well-known", LoomWeb do
    get "/apple-app-site-association", WellKnownController, :apple_app_site_association
  end

  scope "/", LoomWeb do
    pipe_through :browser

    get "/", SpaController, :index
  end
end
