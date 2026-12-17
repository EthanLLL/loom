defmodule LoomWeb.AppPluginControllerTest do
  # The app's registry is the global one.
  use LoomWeb.ConnCase, async: false

  alias Loom.Apps

  setup do
    name = "plugin-#{System.unique_integer([:positive])}"
    web = Path.join(Apps.dir(name), "web")
    File.mkdir_p!(web)
    File.write!(Path.join(web, "index.html"), "<p>x</p>")
    File.write!(Path.join(web, "loom-plugin.js"), "export function activate() {}")

    on_exit(fn ->
      Apps.delete(name)
      File.rm_rf!(Apps.dir(name))
    end)

    {:ok, app} = Apps.put(name, %{})
    %{name: name, plugin: app.plugin}
  end

  test "serves the registry's copy as a module, cached for good, with no token", %{
    conn: conn,
    plugin: plugin
  } do
    conn = get(conn, plugin)
    assert response(conn, 200) == "export function activate() {}"
    assert response_content_type(conn, :js) =~ "text/javascript"
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "only an app's current plugin", %{conn: conn, name: name} do
    assert conn |> get("/app-plugins/#{name}/0000000000000000.js") |> response(404)
    assert conn |> get("/app-plugins/nobody/0000000000000000.js") |> response(404)
    assert conn |> get("/app-plugins/#{name}/..%2F..%2Fapps.json") |> response(404)
  end
end
