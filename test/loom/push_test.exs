defmodule Loom.PushTest do
  use ExUnit.Case, async: false

  alias Loom.Push

  setup do
    path = Path.join(System.tmp_dir!(), "loom-push-#{System.unique_integer([:positive])}.json")
    test = self()

    deliver = fn sub, payload, _keys, subject ->
      send(test, {:delivered, sub.endpoint, Jason.decode!(payload), subject})
      {:ok, 201, ""}
    end

    name = :"push_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Push, name: name, path: path, deliver: deliver})
    on_exit(fn -> File.rm(path) end)
    {:ok, server: name, pid: pid, path: path}
  end

  defp subscription(n) do
    %{
      "endpoint" => "https://push.example/#{n}",
      "keys" => %{"p256dh" => "BCVxsr7N_eNgVRqvHtD0zQ", "auth" => "BTBZMqHH6r4Tts7J_aSIgg"}
    }
  end

  defp turn_ended(pid, id, outcome) do
    send(pid, {:turn_ended, id, %{title: "周报", outcome: outcome}})
  end

  test "a login that is gone takes its subscriptions with it, and only its own", %{
    server: server,
    pid: pid,
    path: path
  } do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [login: "L1"], server)
    {:ok, _} = Push.subscribe(subscription(2), "https://loom.example", [login: "L2"], server)
    {:ok, _} = Push.subscribe(subscription(3), "https://loom.example", [], server)

    # What `Loom.Auth` broadcasts on a revoke or an expiry.
    send(pid, {:login_gone, "L1"})

    assert server |> Push.list() |> Enum.map(& &1.endpoint) |> Enum.sort() ==
             ["https://push.example/2", "https://push.example/3"]

    # Kept across a restart.
    assert %{"subscriptions" => subs} = path |> File.read!() |> Jason.decode!()
    assert Enum.find(subs, &(&1["endpoint"] == "https://push.example/2"))["login"] == "L2"
  end

  test "Loom.Auth announces a revoked login where Push listens" do
    Phoenix.PubSub.subscribe(Loom.PubSub, Loom.Auth.logins_topic())
    token = Loom.Auth.mint_token()
    {:ok, login} = Loom.Auth.verify_token(token)
    :ok = Loom.Auth.revoke(login)
    assert_receive {:login_gone, ^login}
  end

  test "makes a key pair once and keeps it", %{server: server, path: path} do
    key = Push.public_key(server)
    assert byte_size(Loom.Push.WebPush.decode!(key)) == 65
    assert %{"public" => ^key} = path |> File.read!() |> Jason.decode!()
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
  end

  test "a turn end reaches every device, linking back to the session", %{server: server, pid: pid} do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], server)
    {:ok, _} = Push.subscribe(subscription(2), "https://loom.example/", [], server)

    turn_ended(pid, "a_1", {:ok, "**Done**: wrote `W42.md`\n\nsee [it](x)"})

    for n <- [1, 2] do
      endpoint = "https://push.example/#{n}"

      assert_receive {:delivered, ^endpoint,
                      %{
                        "web_push" => 8030,
                        "notification" => %{
                          "title" => "周报",
                          "body" => "Done: wrote W42.md see it",
                          "navigate" => "https://loom.example/?session=a_1",
                          "tag" => "a_1"
                        }
                      }, "https://loom.example"}
    end
  end

  test "an error says so, and a long reply is cut", %{server: server, pid: pid} do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], server)

    turn_ended(pid, "a_1", {:error, "503 Bedrock is unable to process your request"})

    assert_receive {:delivered, _, %{"notification" => %{"body" => "Failed: 503 Bedrock" <> _}},
                    _}

    turn_ended(pid, "a_1", {:ok, String.duplicate("字", 500)})
    assert_receive {:delivered, _, %{"notification" => %{"body" => body}}, _}
    assert String.length(body) == 180
    assert String.ends_with?(body, "…")
  end

  test "a device looking at the session is left alone, until it looks away", %{
    server: server,
    pid: pid
  } do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], server)
    {:ok, _} = Push.subscribe(subscription(2), "https://loom.example", [], server)
    channel = spawn(fn -> Process.sleep(:infinity) end)

    Push.watching("https://push.example/1", "a_1", channel, server)
    turn_ended(pid, "a_1", {:ok, nil})
    assert_receive {:delivered, "https://push.example/2", _, _}
    refute_receive {:delivered, "https://push.example/1", _, _}, 100

    # Another session still reaches it.
    turn_ended(pid, "a_2", {:ok, nil})
    assert_receive {:delivered, "https://push.example/1", _, _}
    assert_receive {:delivered, "https://push.example/2", _, _}

    # Its channel going away is the device going away.
    Process.exit(channel, :kill)
    _ = Push.list(server)
    turn_ended(pid, "a_1", {:ok, nil})
    assert_receive {:delivered, "https://push.example/1", _, _}
  end

  test "a desktop can be looking at several sessions at once", %{server: server, pid: pid} do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], server)
    Push.watching("https://push.example/1", ["a_1", "a_2"], self(), server)
    turn_ended(pid, "a_1", {:ok, nil})
    turn_ended(pid, "a_2", {:ok, nil})
    refute_receive {:delivered, "https://push.example/1", _, _}, 100
    turn_ended(pid, "a_3", {:ok, nil})
    assert_receive {:delivered, "https://push.example/1", _, _}

    Push.watching("https://push.example/1", [], self(), server)
    turn_ended(pid, "a_1", {:ok, nil})
    assert_receive {:delivered, "https://push.example/1", _, _}
  end

  test "hidden counts as not looking", %{server: server, pid: pid} do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], server)
    Push.watching("https://push.example/1", "a_1", self(), server)
    Push.watching("https://push.example/1", nil, self(), server)
    turn_ended(pid, "a_1", {:ok, nil})
    assert_receive {:delivered, "https://push.example/1", _, _}
  end

  test "a subscription the push service says is gone is dropped", %{path: path} do
    test = self()

    gone = fn sub, _payload, _keys, _subject ->
      send(test, {:tried, sub.endpoint})
      {:ok, 410, ""}
    end

    name = :"push_gone_#{System.unique_integer([:positive])}"
    other = Path.rootname(path) <> "-gone.json"
    pid = start_supervised!({Push, name: name, path: other, deliver: gone}, id: :gone)
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], name)

    turn_ended(pid, "a_1", {:ok, nil})
    assert_receive {:tried, _}
    Process.sleep(50)
    assert Push.list(name) == []
    File.rm(other)
  end

  test "turning on can ask for a notification straight away", %{server: server} do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [test: true], server)
    assert_receive {:delivered, _, %{"notification" => %{"body" => "Notifications are on."}}, _}
  end

  test "signs as the origin, or a stand-in where Apple would refuse it", %{server: server} do
    {:ok, _} = Push.subscribe(subscription(1), "http://localhost:4000", [test: true], server)

    assert_receive {:delivered, _, %{"notification" => %{"navigate" => "http://localhost:4000/"}},
                    "mailto:" <> _}
  end

  test "refuses what is not a subscription", %{server: server} do
    assert {:error, :invalid} =
             Push.subscribe(%{"endpoint" => "http://x"}, "https://l", [], server)

    assert {:error, :invalid} =
             Push.subscribe(
               put_in(subscription(1)["endpoint"], "http://x/1"),
               "https://l",
               [],
               server
             )

    assert {:error, :invalid} = Push.subscribe(subscription(1), "javascript:x", [], server)
    assert Push.list(server) == []
  end

  describe "an app's APNs token" do
    setup do
      previous = Application.get_env(:loom, Loom.Push.APNs)

      Application.put_env(:loom, Loom.Push.APNs,
        key_file: "/nonexistent.p8",
        key_id: "KEY0000001",
        team_id: "TEAM000001"
      )

      on_exit(fn -> Application.put_env(:loom, Loom.Push.APNs, previous || []) end)
    end

    defp apns(token, sandbox \\ false),
      do: %{"apns" => %{"token" => token, "topic" => "com.example.loom", "sandbox" => sandbox}}

    test "is known by Apple's URL for it and sent the app's payload", %{server: server, pid: pid} do
      assert {:ok, "https://api.push.apple.com/3/device/" <> "ab12" <> _ = endpoint} =
               Push.subscribe(
                 apns("AB12" <> String.duplicate("0", 60)),
                 "https://loom.example",
                 [],
                 server
               )

      assert {:ok, "https://api.sandbox.push.apple.com/3/device/" <> _} =
               Push.subscribe(
                 apns(String.duplicate("1", 64), true),
                 "https://loom.example",
                 [],
                 server
               )

      turn_ended(pid, "a_1", {:ok, "Done."})

      assert_receive {:delivered, ^endpoint,
                      %{
                        "aps" => %{
                          "alert" => %{"title" => "周报", "body" => "Done."},
                          "thread-id" => "a_1"
                        },
                        "session" => "a_1"
                      }, _}

      assert [%{topic: "com.example.loom"}, %{topic: "com.example.loom"}] = Push.list(server)
    end

    test "refuses what is not a token, or without a key", %{server: server} do
      assert {:error, :invalid} = Push.subscribe(apns("not hex"), "https://l", [], server)
      Application.put_env(:loom, Loom.Push.APNs, [])

      assert {:error, :invalid} =
               Push.subscribe(apns(String.duplicate("a", 64)), "https://l", [], server)
    end

    test "a token Apple calls bad is dropped", %{path: path} do
      bad = fn _sub, _payload, _keys, _subject -> {:ok, 400, ~s({"reason":"BadDeviceToken"})} end
      name = :"push_bad_#{System.unique_integer([:positive])}"
      other = Path.rootname(path) <> "-bad.json"
      pid = start_supervised!({Push, name: name, path: other, deliver: bad}, id: :bad)
      {:ok, _} = Push.subscribe(apns(String.duplicate("a", 64)), "https://l", [], name)

      turn_ended(pid, "a_1", {:ok, nil})
      Process.sleep(50)
      assert Push.list(name) == []
      File.rm(other)
    end
  end

  test "subscriptions survive a restart", %{server: server, path: path} do
    {:ok, _} = Push.subscribe(subscription(1), "https://loom.example", [], server)
    key = Push.public_key(server)
    stop_supervised!(Push)

    name = :"push_again_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Push, name: name, path: path, deliver: fn _, _, _, _ -> {:ok, 201, ""} end}
    )

    assert Push.public_key(name) == key

    assert [%{endpoint: "https://push.example/1", origin: "https://loom.example"}] =
             Push.list(name)
  end
end
