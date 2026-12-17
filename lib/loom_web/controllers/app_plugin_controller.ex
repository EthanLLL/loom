defmodule LoomWeb.AppPluginController do
  @moduledoc """
  `GET /app-plugins/:name/:file`: an app's plugin, the registry's copy of its
  `web/loom-plugin.js` (`Loom.Apps`), which the browser's Loom imports before
  its UI loads (`frontend/src/extend/plugins.ts`).

  `GET /api/plugins` lists them, asked by every page load before it imports
  any, so a plugin `put` since runs at the next reload.

  Unauthenticated, as the icons are: `import()` sends no bearer token. The
  name is the hash of the file's bytes, so it is not guessed, and only an
  app's current plugin is served; an app's own page, on the apps' origin, is
  open to whoever reaches it anyway. Cached for good, since a new version is
  a new name.
  """
  use LoomWeb, :controller

  def index(conn, _params) do
    plugins =
      for %{plugin: plugin} = app <- Loom.Apps.list(),
          plugin != nil,
          do: Map.take(app, [:name, :title, :url, :plugin])

    json(conn, %{plugins: plugins})
  end

  def show(conn, %{"name" => name, "file" => file}) do
    with {:ok, path} <- Loom.Apps.plugin(name, file),
         true <- File.regular?(path) do
      conn
      |> put_resp_content_type("text/javascript")
      |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_file(200, path)
    else
      _ -> send_resp(conn, 404, "")
    end
  end
end
