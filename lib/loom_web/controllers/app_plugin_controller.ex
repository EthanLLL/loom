defmodule LoomWeb.AppPluginController do
  @moduledoc """
  Apps' plugins for the browser's Loom (`Loom.Apps.plugins/0`), which it
  imports before its UI loads (`frontend/src/extend/plugins.ts`).

  - `GET /api/plugins` lists them as they are on disk now; every page load
    asks, so a plugin added, changed or switched off runs or stops at the
    next reload.
  - `GET /app-plugins/:name/:file` is one, Loom's copy. Unauthenticated, as
    the icons are: `import()` sends no bearer token. The name is the hash of
    the file's bytes, so it is not guessed, and an app's files are open on
    the apps' origin anyway. Cached for good, since a new version is a new
    name.
  """
  use LoomWeb, :controller

  def index(conn, _params), do: json(conn, %{plugins: Loom.Apps.plugins()})

  def show(conn, %{"name" => name, "file" => file}) do
    case Loom.Apps.plugin(name, file) do
      {:ok, path} ->
        conn
        |> put_resp_content_type("text/javascript")
        |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> send_file(200, path)

      :error ->
        send_resp(conn, 404, "")
    end
  end
end
