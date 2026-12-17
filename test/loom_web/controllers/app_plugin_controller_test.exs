defmodule LoomWeb.AppPluginControllerTest do
  # The app's registry is the global one.
  use LoomWeb.ConnCase, async: false

  alias Loom.Apps

  setup %{conn: conn} do
    name = "plugin-#{System.unique_integer([:positive])}"
    web = Path.join(Apps.dir(name), "web")
    File.mkdir_p!(Path.join(web, "loom-plugins"))
    File.write!(Path.join(web, "index.html"), "<p>x</p>")
    File.write!(Path.join(web, "loom-plugins/10-bg.js"), "export function activate() {}")

    on_exit(fn ->
      Apps.delete(name)
      File.rm_rf!(Apps.dir(name))
    end)

    {:ok, _} = Apps.put(name, %{})
    authed = put_req_header(conn, "authorization", "Bearer " <> Loom.Auth.mint_token())
    %{name: name, authed: authed}
  end

  defp mine(conn, name) do
    %{"plugins" => plugins} = conn |> get("/api/plugins") |> json_response(200)
    Enum.filter(plugins, &(&1["app"] == name))
  end

  test "lists them signed in, and serves each as a module cached for good, with no token", %{
    conn: conn,
    authed: authed,
    name: name
  } do
    assert conn |> get("/api/plugins") |> response(401)
    id = "#{name}/10-bg"
    assert [%{"id" => ^id, "name" => "bg", "src" => src}] = mine(authed, name)

    conn = get(conn, src)
    assert response(conn, 200) == "export function activate() {}"
    assert response_content_type(conn, :js) =~ "text/javascript"
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "only an app's own copies", %{conn: conn, name: name} do
    assert conn |> get("/app-plugins/#{name}/0000000000000000.js") |> response(404)
    assert conn |> get("/app-plugins/nobody/0000000000000000.js") |> response(404)
    assert conn |> get("/app-plugins/#{name}/..%2F..%2Fapps.json") |> response(404)
  end
end
