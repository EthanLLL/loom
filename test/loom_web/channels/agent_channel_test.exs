defmodule LoomWeb.AgentChannelTest do
  @moduledoc """
  The wire contract the browser client is written against.

  The client's state machine depends on three things holding: the join reply
  carries a snapshot it can start from, events arrive with a monotonic `seq` so a
  reconnect can ask for only the gap, and deltas arrive separately with a
  `block_id` it can match against the event that supersedes them.
  """
  use LoomWeb.ChannelCase, async: false

  alias Loom.Agent
  alias Loom.BackendStub
  alias LoomWeb.AgentChannel
  alias LoomWeb.UserSocket

  setup do
    data_dir = Path.join(System.tmp_dir!(), "loom-chan-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:loom, Loom.Agent, [])

    Application.put_env(
      :loom,
      Loom.Agent,
      previous
      |> Keyword.put(:data_dir, data_dir)
      |> Keyword.put(:backends, %{claude_code: BackendStub, codex: BackendStub})
    )

    start_supervised!({BackendStub, notify: self()})

    id = "a_chan_#{System.unique_integer([:positive])}"
    {:ok, _pid} = Agent.start_session(id, backend: :claude_code)

    on_exit(fn ->
      for %{id: live} <- Agent.list_sessions(), do: Agent.stop_session(live)
      Process.sleep(50)
      Application.put_env(:loom, Loom.Agent, previous)
      File.rm_rf(data_dir)
    end)

    {:ok, id: id}
  end

  defp attach(id, params \\ %{}) do
    socket(UserSocket, nil, %{})
    |> subscribe_and_join(AgentChannel, "agent:#{id}", params)
  end

  defp backend_sends(id, out) do
    [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
    send(pid, {:stub, out})
    _ = :sys.get_state(pid)
    :ok
  end

  describe "joining" do
    test "the reply is a snapshot the client can start from", %{id: id} do
      assert {:ok, snapshot, _socket} = attach(id)

      assert snapshot.meta.id == id
      assert snapshot.meta.status == :idle
      assert snapshot.meta.backend == :claude_code
      assert is_integer(snapshot.last_seq)
      assert is_list(snapshot.events)
    end

    test "joining with since_seq returns only the gap", %{id: id} do
      {:ok, first, socket} = attach(id)
      Process.unlink(socket.channel_pid)
      leave(socket)

      Agent.submit(id, "while away")
      BackendStub.await_turn()

      assert {:ok, snapshot, _socket} = attach(id, %{"since_seq" => first.last_seq})
      assert Enum.all?(snapshot.events, &(&1.seq > first.last_seq))
      assert Enum.any?(snapshot.events, &(&1.kind == :user))
    end

    test "a cold join gets only the newest events that fit; history has the rest", %{id: id} do
      big = String.duplicate("x", 100_000)

      for n <- 1..5,
          do: backend_sends(id, [{:event, :assistant_text, %{block_id: "b#{n}", text: big}}])

      {:ok, snapshot, socket} = attach(id)
      texts = Enum.filter(snapshot.events, &(&1.kind == :assistant_text))
      assert length(texts) == 2
      [first | _] = snapshot.events
      assert snapshot.truncated_before == first.seq - 1
      assert List.last(snapshot.events).seq == snapshot.last_seq

      ref = push(socket, "history", %{"before" => first.seq})
      assert_reply ref, :ok, %{events: older}
      assert Enum.count(older, &(&1.kind == :assistant_text)) == 3
    end

    test "a rejoin is not cut, so the client is left no hole", %{id: id} do
      :ok = Agent.rename(id, "held already")
      {:ok, first, socket} = attach(id)
      assert first.last_seq > 0
      Process.unlink(socket.channel_pid)
      leave(socket)
      big = String.duplicate("x", 100_000)

      for n <- 1..5,
          do: backend_sends(id, [{:event, :assistant_text, %{block_id: "b#{n}", text: big}}])

      {:ok, snapshot, _socket} = attach(id, %{"since_seq" => first.last_seq})
      assert Enum.count(snapshot.events, &(&1.kind == :assistant_text)) == 5
    end

    test "joining a session that does not exist is refused" do
      assert {:error, _} = attach("a_not_a_session")
    end
  end

  describe "submitting" do
    test "an idle session reports the turn started", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)

      ref = push(socket, "submit", %{"text" => "hello", "client_msg_id" => "c1"})
      assert_reply ref, :ok, %{status: :started}

      assert BackendStub.await_turn() == "hello"
      # The client reconciles its optimistic bubble by client_msg_id.
      assert_push "event", %{kind: :user, payload: %{client_msg_id: "c1", status: :sent}}
    end

    test "a message sent mid-turn reports that it joined the turn", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      push(socket, "submit", %{"text" => "first"})
      BackendStub.await_turn()

      ref = push(socket, "submit", %{"text" => "second"})
      assert_reply ref, :ok, %{status: :steered}

      assert BackendStub.await_steer() == "second"
    end

    test "a refused steer comes back undelivered and is broadcast", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      push(socket, "submit", %{"text" => "first"})
      BackendStub.await_turn()
      BackendStub.fail_next_steer()

      ref = push(socket, "submit", %{"text" => "second"})
      assert_reply ref, :ok, %{status: :undelivered}
      assert_push "event", %{kind: :user, seq: seq, payload: %{text: "second"}}
      assert_push "event", %{kind: :undelivered, payload: %{seq: ^seq}}
    end

    test "a submit with no text is rejected rather than crashing the channel", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      ref = push(socket, "submit", %{})
      assert_reply ref, :error, %{reason: reason}
      assert reason =~ "text"
    end

    test "attachments travel as the objects the upload returned", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)

      tmp = Path.join(System.tmp_dir!(), "chan-att-#{System.unique_integer([:positive])}")
      File.write!(tmp, "hi")
      {:ok, file} = Loom.Agent.Files.store(id, %{filename: "note.txt", path: tmp})
      File.rm(tmp)

      ref =
        push(socket, "submit", %{
          "text" => "look at this",
          "files" => [%{"path" => file.path, "name" => file.name}]
        })

      assert_reply ref, :ok, %{status: :started}
      assert BackendStub.await_turn() =~ file.path
      assert_push "event", %{kind: :user, payload: %{files: [%{name: "note.txt"}]}}
    end

    test "a path the session does not own is refused", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)

      ref = push(socket, "submit", %{"text" => "read it", "files" => ["/etc/passwd"]})
      assert_reply ref, :error, %{reason: reason}
      assert reason =~ "not_an_attachment"
      BackendStub.refute_turn()
    end
  end

  describe "interrupting" do
    test "is passed on; the turn ends when the backend says so", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      push(socket, "submit", %{"text" => "a long job"})
      BackendStub.await_turn()

      ref = push(socket, "interrupt", %{})
      assert_reply ref, :ok
      assert_receive :stub_interrupt
      refute_push "event", %{kind: :status, payload: %{status: :idle}}

      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      send(pid, {:stub, [{:ended, :interrupted, %{}}]})
      assert_push "event", %{kind: :turn_done, payload: %{reason: :interrupted}}
      assert_push "event", %{kind: :status, payload: %{status: :idle}}
      BackendStub.refute_turn()
    end

    test "a refusal reaches the client", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      push(socket, "submit", %{"text" => "a long job"})
      BackendStub.await_turn()
      BackendStub.fail_next_interrupt()

      ref = push(socket, "interrupt", %{})
      assert_reply ref, :error, %{reason: reason}
      assert reason =~ "refused"
    end
  end

  describe "renaming" do
    test "is accepted and broadcast", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)

      ref = push(socket, "rename", %{"title" => "the good branch"})
      assert_reply ref, :ok
      assert_push "event", %{kind: :renamed, payload: %{title: "the good branch"}}
    end

    test "an empty title is refused", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      ref = push(socket, "rename", %{"title" => "   "})
      assert_reply ref, :error, %{reason: "empty"}
    end
  end

  describe "the two layers reaching the client" do
    test "events are pushed with a monotonic seq", %{id: id} do
      {:ok, snapshot, _socket} = attach(id)
      Agent.submit(id, "hello")
      BackendStub.await_turn()

      assert_push "event", %{kind: :user, seq: first_seq}
      assert first_seq > snapshot.last_seq

      backend_sends(id, [{:event, :assistant_text, %{block_id: "b1", text: "hi"}}])
      assert_push "event", %{kind: :assistant_text, seq: later_seq}
      assert later_seq > first_seq
    end

    test "deltas arrive on their own channel event, matchable by block_id", %{id: id} do
      {:ok, _snapshot, _socket} = attach(id)
      Agent.submit(id, "hello")
      BackendStub.await_turn()

      backend_sends(id, [
        {:delta, %{block_id: "b1", type: :block_start, block_type: :text}},
        {:delta, %{block_id: "b1", type: :text, chunk: "hi"}},
        {:event, :assistant_text, %{block_id: "b1", text: "hi"}}
      ])

      assert_push "delta", %{block_id: "b1", type: :block_start}
      assert_push "delta", %{block_id: "b1", type: :text, chunk: "hi"}
      # Same block_id, so the client replaces the placeholder rather than
      # appending a duplicate.
      assert_push "event", %{kind: :assistant_text, payload: %{block_id: "b1"}}
    end

    test "streaming tool output reaches the client under the tool card's id", %{id: id} do
      {:ok, _snapshot, _socket} = attach(id)
      Agent.submit(id, "build it")
      BackendStub.await_turn()

      backend_sends(id, [
        {:event, :tool_use, %{id: "t1", block_id: "t1", name: "shell", input: %{}}},
        {:delta, %{block_id: "t1", type: :tool_output, chunk: "compiling...\n"}}
      ])

      assert_push "event", %{kind: :tool_use, payload: %{block_id: "t1"}}
      assert_push "delta", %{block_id: "t1", type: :tool_output, chunk: "compiling...\n"}
    end

    test "two devices both see every status transition", %{id: id} do
      {:ok, _s1, _one} = attach(id)
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))

      Agent.submit(id, "go")
      BackendStub.await_turn()

      assert_push "event", %{kind: :status, payload: %{status: :starting}}
      assert_receive {:agent_event, ^id, %{kind: :status, payload: %{status: :starting}}}
    end
  end

  describe "history" do
    test "pages of the transcript on disk, either side of a seq", %{id: id} do
      {:ok, _snapshot, socket} = attach(id)
      for n <- 1..3, do: Agent.rename(id, "title #{n}")
      {:ok, %{events: all}, _} = attach(id)
      [a, b, c] = all |> Enum.filter(&(&1.kind == :renamed)) |> Enum.map(& &1.seq)

      ref = push(socket, "history", %{"before" => c, "limit" => 2})
      assert_reply ref, :ok, %{events: [%{seq: ^a}, %{seq: ^b}], more: _}

      ref = push(socket, "history", %{"from" => b})
      assert_reply ref, :ok, %{events: [%{seq: ^b}, %{seq: ^c} | _], more: false}

      ref = push(socket, "history", %{"before" => "x"})
      assert_reply ref, :error, %{reason: _}
    end
  end
end
