defmodule LoomWeb.LobbyChannelTest do
  @moduledoc """
  The sidebar's contract: the join reply is the whole list, and from then on
  every change to a session's header arrives as a push — no polling.
  """
  use LoomWeb.ChannelCase, async: false

  alias Loom.Agent
  alias Loom.BackendStub
  alias LoomWeb.LobbyChannel
  alias LoomWeb.UserSocket

  setup do
    data_dir = Path.join(System.tmp_dir!(), "loom-lobby-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:loom, Loom.Agent, [])

    Application.put_env(
      :loom,
      Loom.Agent,
      previous
      |> Keyword.put(:data_dir, data_dir)
      |> Keyword.put(:backends, %{claude_code: BackendStub, codex: BackendStub})
    )

    start_supervised!({BackendStub, notify: self()})

    id = "a_lobby_#{System.unique_integer([:positive])}"
    {:ok, _pid} = Agent.start_session(id, backend: :claude_code)

    on_exit(fn ->
      for %{id: live} <- Agent.list_sessions(), do: Agent.stop_session(live)
      Process.sleep(50)
      Application.put_env(:loom, Loom.Agent, previous)
      File.rm_rf(data_dir)
    end)

    {:ok, id: id}
  end

  defp join_lobby do
    socket(UserSocket, nil, %{}) |> subscribe_and_join(LobbyChannel, "agents", %{})
  end

  test "the join reply is the whole session list", %{id: id} do
    assert {:ok, %{sessions: sessions}, _socket} = join_lobby()
    assert [%{id: ^id, status: :idle, seq: seq}] = sessions
    assert is_integer(seq)
  end

  test "a device says which session it is showing, for notifications" do
    {:ok, _reply, socket} = join_lobby()
    push(socket, "watching", %{"endpoint" => "https://push.example/lobby", "session" => "a_1"})

    assert_eventually(fn ->
      match?({["a_1"], _, _}, :sys.get_state(Loom.Push).watching["https://push.example/lobby"])
    end)

    push(socket, "watching", %{
      "endpoint" => "https://push.example/lobby",
      "sessions" => ["a_1", "a_2"]
    })

    assert_eventually(fn ->
      match?(
        {["a_1", "a_2"], _, _},
        :sys.get_state(Loom.Push).watching["https://push.example/lobby"]
      )
    end)

    push(socket, "watching", %{"endpoint" => "https://push.example/lobby", "session" => nil})

    assert_eventually(fn ->
      !Map.has_key?(:sys.get_state(Loom.Push).watching, "https://push.example/lobby")
    end)
  end

  defp assert_eventually(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(20) && assert_eventually(fun, tries - 1)
    end
  end

  test "a rename is pushed with a newer seq", %{id: id} do
    {:ok, %{sessions: [%{seq: before}]}, _socket} = join_lobby()

    :ok = Agent.rename(id, "Loom")

    assert_push "session", %{id: ^id, title: "Loom", seq: seq}
    assert seq > before
  end

  test "a move is pushed like any header change", %{id: id} do
    {:ok, _reply, _socket} = join_lobby()

    :ok = Agent.move(id, "family/体重")

    assert_push "session", %{id: ^id, directory: "family/体重"}
  end

  test "search is answered by ref, and finds what was typed", %{id: id} do
    {:ok, _reply, socket} = join_lobby()
    {:ok, :started} = Agent.submit(id, "find the lobby needle")

    ref = push(socket, "search", %{"q" => "needle"})
    assert_reply ref, :ok, %{hits: [%{id: ^id, kind: "user", match: "needle"}]}
  end

  test "status changes through a turn are pushed", %{id: id} do
    {:ok, _reply, _socket} = join_lobby()

    {:ok, :started} = Agent.submit(id, "hello")
    BackendStub.await_turn()
    assert_push "session", %{id: ^id, status: :starting, title: "hello"}

    [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
    send(pid, {:stub, [{:ended, :completed, %{}}]})
    assert_push "session", %{id: ^id, status: :idle, turns: 1}
  end

  test "a new session is pushed, and a deleted one is removed" do
    {:ok, _reply, _socket} = join_lobby()

    other = "a_lobby_new_#{System.unique_integer([:positive])}"
    {:ok, _pid} = Agent.start_session(other, backend: :claude_code)
    assert_push "session", %{id: ^other}

    Agent.delete_session(other)
    assert_push "removed", %{id: ^other}
  end

  describe "directory order" do
    setup do
      on_exit(fn -> Agent.DirectoryOrder.put([]) end)
    end

    test "is in the join reply, set by a push, and pushed to every device" do
      :ok = Agent.DirectoryOrder.put(["b"])
      assert {:ok, %{directory_order: ["b"]}, socket} = join_lobby()

      ref = push(socket, "directory_order", %{"order" => ["生活", "b"]})
      assert_reply ref, :ok
      assert_push "directory_order", %{order: ["生活", "b"]}

      ref = push(socket, "directory_order", %{"order" => [".."]})
      assert_reply ref, :error, %{reason: :invalid_directory}
    end

    test "follows a renamed directory", %{id: id} do
      :ok = Agent.move(id, "old")
      :ok = Agent.DirectoryOrder.put(["x", "old"])
      :ok = Agent.move_directory("old", "new")
      assert Agent.DirectoryOrder.list() == ["x", "new"]
    end
  end
end
