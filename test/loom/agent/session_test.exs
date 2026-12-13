defmodule Loom.Agent.SessionTest do
  @moduledoc """
  What the session owns now that the backend owns the agent loop: the status,
  the transcript, and the header that survives a restart.

  The rules under test are the ones in `docs/architecture.md` §2.2: only a
  user's message starts a turn, and only the backend's word starts and ends one
  after that — a stop included.
  """
  # Not async: the stub has a fixed name and the backend map is global config.
  use ExUnit.Case, async: false

  alias Loom.Agent
  alias Loom.Agent.Store
  alias Loom.BackendStub

  setup do
    data_dir =
      Path.join(System.tmp_dir!(), "loom-session-#{System.unique_integer([:positive])}")

    previous = Application.get_env(:loom, Loom.Agent, [])

    Application.put_env(
      :loom,
      Loom.Agent,
      previous
      |> Keyword.put(:data_dir, data_dir)
      |> Keyword.put(:backends, %{claude_code: BackendStub, codex: BackendStub})
    )

    start_supervised!({BackendStub, notify: self()})

    on_exit(fn ->
      for %{id: id} <- Agent.list_sessions(), do: Agent.stop_session(id)
      Process.sleep(50)
      Application.put_env(:loom, Loom.Agent, previous)
      File.rm_rf(data_dir)
    end)

    {:ok, data_dir: data_dir}
  end

  defp new_session(opts \\ []) do
    id = "a_s#{System.unique_integer([:positive])}"
    {:ok, _pid} = Agent.start_session(id, Keyword.merge([backend: :claude_code], opts))
    id
  end

  # Drive the backend's output directly; the session forwards it to the stub's
  # decode/2, which hands it back unchanged.
  defp backend_sends(id, out) do
    [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
    send(pid, {:stub, out})
    # Round-trip a call so the message is processed before the test continues.
    _ = :sys.get_state(pid)
    :ok
  end

  defp assert_eventually(fun, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn ->
      if fun.(), do: :ok, else: Process.sleep(20)
    end)
    |> Enum.find(fn result ->
      result == :ok or System.monotonic_time(:millisecond) > deadline
    end)
    |> case do
      :ok -> :ok
      _ -> flunk("condition never became true")
    end
  end

  defp finish_turn(id, payload \\ %{}) do
    backend_sends(id, [{:ended, :completed, payload}])
  end

  describe "starting a session" do
    test "requires a backend and will not pick one" do
      # The binding is permanent — the conversation lives in that engine's own
      # store — so a wrong guess is unrecoverable.
      assert {:error, {:backend_required, nil}} = Agent.start_session("a_nope", [])

      assert {:error, {:backend_required, "bogus"}} =
               Agent.start_session("a_nope", backend: "bogus")
    end

    test "records the backend in the header so a restart reattaches to the right one" do
      id = new_session()
      assert {:ok, meta} = Store.read_meta(id)
      assert meta.backend == "claude_code"
      assert meta.stub_ref == "stub-#{id}"
    end

    test "starts idle, with nothing sent to the backend" do
      id = new_session()
      assert Agent.info(id).status == :idle
      BackendStub.refute_turn()
    end
  end

  describe "submitting" do
    test "an idle session starts a turn immediately" do
      id = new_session()

      assert {:ok, :started} = Agent.submit(id, "do the thing")
      assert BackendStub.await_turn() == "do the thing"
      assert Agent.info(id).status == :starting
    end

    test "the session is named after its first message" do
      id = new_session()
      Agent.submit(id, "fix the login bug\nand also the logout one")
      assert Agent.info(id).title == "fix the login bug"
    end

    test "an empty message is refused" do
      id = new_session()
      assert {:error, :empty} = Agent.submit(id, "   ")
      BackendStub.refute_turn()
    end

    test "a message sent mid-turn joins that turn instead of waiting" do
      # Both backends inject it into the running turn (measured). Queuing it
      # would throw away the one thing that makes typing mid-turn useful: the
      # instruction landing before the work is finished.
      id = new_session()
      Agent.submit(id, "first")
      BackendStub.await_turn()

      assert {:ok, :steered} = Agent.submit(id, "actually, not like that")

      assert BackendStub.await_steer() == "actually, not like that"
      # Not a new turn.
      BackendStub.refute_turn()
      assert Agent.info(id).status == :starting
    end

    test "a refused steer is marked undelivered, and nothing tries it again" do
      # Codex refuses when the turn ended between us deciding to steer and the
      # call landing.
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "first")
      BackendStub.await_turn()
      BackendStub.fail_next_steer()

      assert {:ok, :undelivered} = Agent.submit(id, "second")
      assert_receive {:agent_event, ^id, %{kind: :user, seq: seq, payload: %{text: "second"}}}
      assert_receive {:agent_event, ^id, %{kind: :undelivered, payload: %{seq: ^seq}}}
      assert Agent.info(id).status == :starting

      finish_turn(id)
      BackendStub.refute_turn()
      refute Map.has_key?(Agent.info(id), :queue)
    end

    test "a steer the backend refuses later is marked undelivered by its ref" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "first")
      BackendStub.await_turn()
      assert {:ok, :steered} = Agent.submit(id, "second")
      assert_receive {:agent_event, ^id, %{kind: :user, seq: seq, payload: %{text: "second"}}}

      backend_sends(id, [{:undelivered, seq, "throttled"}])

      assert_receive {:agent_event, ^id,
                      %{kind: :undelivered, payload: %{seq: ^seq, message: "throttled"}}}

      assert Agent.info(id).status == :starting
    end

    test "a turn ending with an empty queue goes idle" do
      id = new_session()
      Agent.submit(id, "hello")
      BackendStub.await_turn()
      finish_turn(id)

      assert Agent.info(id).status == :idle
      BackendStub.refute_turn()
    end

    test "a backend that refuses to start reports it, marks the message, and stays idle" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      BackendStub.fail_next_turn()

      assert {:ok, :undelivered} = Agent.submit(id, "go")

      assert_receive {:agent_event, ^id, %{kind: :user, seq: seq}}, 500
      assert_receive {:agent_event, ^id, %{kind: :error, payload: %{message: message}}}, 500
      assert message =~ "stub refused"
      assert_receive {:agent_event, ^id, %{kind: :undelivered, payload: %{seq: ^seq}}}, 500
      assert Agent.info(id).status == :idle
      refute_receive {:agent_event, ^id, %{kind: :status}}, 100
    end

    test "after a failed start the next message goes out on its own" do
      id = new_session()
      BackendStub.fail_next_turn()
      Agent.submit(id, "first attempt")
      assert BackendStub.await_turn() == "first attempt"

      assert {:ok, :started} = Agent.submit(id, "try again")
      assert BackendStub.await_turn() == "try again"
    end
  end

  describe "attachments" do
    # Display text and model text deliberately differ: the event keeps what the
    # user typed plus the file list as data, and only the backend's copy carries
    # the paths. See `Loom.Agent.Files`.

    defp attach(id, filename, content \\ "hi") do
      tmp = Path.join(System.tmp_dir!(), "att-#{System.unique_integer([:positive])}")
      File.write!(tmp, content)
      {:ok, file} = Loom.Agent.Files.store(id, %{filename: filename, path: tmp})
      File.rm(tmp)
      file
    end

    test "the paths reach the backend and the bubble keeps the typed words" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      file = attach(id, "shot.png")

      assert {:ok, :started} = Agent.submit(id, "what is wrong here", files: [file.path])

      sent = BackendStub.await_turn()
      assert sent =~ "what is wrong here"
      assert sent =~ file.path

      assert_receive {:agent_event, ^id, %{kind: :user, payload: payload}}, 500
      # Not folded into the text: a path is 70 characters the user did not type.
      assert payload.text == "what is wrong here"
      assert [%{name: "shot.png"}] = payload.files
    end

    test "an attachment with nothing typed is still a message" do
      # Dragging in a screenshot and pressing send is a normal way to ask.
      id = new_session()
      file = attach(id, "screenshot.png")

      assert {:ok, :started} = Agent.submit(id, "", files: [file.path])
      assert BackendStub.await_turn() =~ file.path
      # And it names the session, which would otherwise show as an opaque id.
      assert Agent.info(id).title == "screenshot.png"
    end

    test "a path outside the session is refused and nothing is sent" do
      # The client supplies the path and the model reads whatever we name, so
      # this is the one check that matters.
      id = new_session()

      assert {:error, {:not_an_attachment, "/etc/passwd"}} =
               Agent.submit(id, "read this", files: ["/etc/passwd"])

      # Refused outright rather than sent without the attachment: a message
      # whose subject silently vanished is worse than an error.
      BackendStub.refute_turn()
      assert {:ok, %{events: []}} = Agent.attach(id, 0)
    end

    test "a mid-turn message carries its attachments into the running turn" do
      id = new_session()
      Agent.submit(id, "start")
      BackendStub.await_turn()
      file = attach(id, "extra.txt")

      assert {:ok, :steered} = Agent.submit(id, "also this", files: [file.path])
      assert BackendStub.await_steer() =~ file.path
    end
  end

  describe "interrupting" do
    setup do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "a long job")
      BackendStub.await_turn()
      {:ok, id: id}
    end

    test "is passed to the backend and changes nothing until it ends the turn", %{id: id} do
      assert :ok = Agent.interrupt(id)
      assert_receive :stub_interrupt, 500
      assert Agent.info(id).status == :starting

      backend_sends(id, [{:started, %{}}])
      assert :ok = Agent.interrupt(id)
      assert Agent.info(id).status == :running
      refute_receive {:agent_event, ^id, %{kind: :turn_done}}, 100
    end

    test "the backend's end is the stop, and nothing else starts", %{id: id} do
      Agent.interrupt(id)
      backend_sends(id, [{:ended, :interrupted, %{}}])

      assert_receive {:agent_event, ^id, %{kind: :turn_done, payload: %{reason: :interrupted}}},
                     500

      assert_receive {:agent_event, ^id, %{kind: :status, payload: %{status: :idle}}}, 500
      assert Agent.info(id).status == :idle
      assert Agent.info(id).turns == 1
      BackendStub.refute_turn()
    end

    test "a refusal is returned and the turn goes on", %{id: id} do
      BackendStub.fail_next_interrupt()
      assert {:error, "stub refused to interrupt"} = Agent.interrupt(id)
      assert Agent.info(id).status == :starting
    end

    test "interrupting an idle session is a no-op", %{id: id} do
      finish_turn(id)
      assert Agent.info(id).status == :idle
      assert Agent.interrupt(id) == :ok
      refute_receive :stub_interrupt, 100
    end
  end

  describe "renaming" do
    test "changes the title locally and tells clients" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))

      assert :ok = Agent.rename(id, "the good branch")

      assert_receive {:agent_event, ^id, %{kind: :renamed, payload: %{title: "the good branch"}}},
                     500

      assert Agent.info(id).title == "the good branch"
      assert {:ok, %{title: "the good branch"}} = Store.read_meta(id)
      # Never pushed to the backend: a title is a sidebar label, not
      # conversation state.
      BackendStub.refute_turn()
    end

    test "an empty title is refused" do
      id = new_session()
      assert {:error, :empty} = Agent.rename(id, "  ")
    end
  end

  describe "unread" do
    test "a finished turn is unread until a device has seen its end" do
      id = new_session()
      refute Agent.info(id).unread
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.lobby_topic())

      Agent.submit(id, "hello")
      BackendStub.await_turn()
      refute Agent.info(id).unread
      finish_turn(id)

      %{unread: true, seq: seq} = Agent.info(id)
      assert_receive {:agent_summary, %{id: ^id, unread: true}}, 500

      Agent.seen(id, seq - 1)
      assert Agent.info(id).unread

      # `seen/2` is a cast; a call after it means it has been handled.
      Agent.seen(id, seq)
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      _ = :sys.get_state(pid)
      refute Agent.info(id).unread
      assert_receive {:agent_summary, %{id: ^id, unread: false}}, 500
    end

    test "a stopped turn is unread too, and both survive a restart" do
      id = new_session()
      Agent.submit(id, "hello")
      BackendStub.await_turn()
      backend_sends(id, [{:ended, :interrupted, %{}}])
      assert Agent.info(id).unread

      Agent.stop_session(id)
      {:ok, _} = Agent.restore_session(id)
      %{unread: true, seq: seq} = Agent.info(id)

      Agent.seen(id, seq)
      Agent.stop_session(id)
      {:ok, _} = Agent.restore_session(id)
      refute Agent.info(id).unread
    end

    test "seeing past the end, or nothing new, changes nothing" do
      id = new_session()
      Agent.seen(id, 10_000)
      Agent.submit(id, "hello")
      BackendStub.await_turn()
      finish_turn(id)
      assert Agent.info(id).unread
    end
  end

  describe "switching the model" do
    test "records it, says so in the transcript, and keeps it across a restart" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      # A new session is named the first model its backend lists.
      assert Agent.info(id).model == "big"

      assert :ok = Agent.set_model(id, "small")

      assert_receive {:agent_event, ^id,
                      %{kind: :model_changed, payload: %{model: "small", label: "Small"}}},
                     500

      assert Agent.info(id).model == "small"
      assert {:ok, %{model: "small"}} = Store.read_meta(id)

      Agent.stop_session(id)
      {:ok, _} = Agent.restore_session(id)
      assert Agent.info(id).model == "small"
    end

    test "a model the backend does not offer is refused" do
      id = new_session()
      assert {:error, _} = Agent.set_model(id, "gigantic")
      assert Agent.info(id).model == "big"
    end
  end

  describe "the transcript" do
    test "events are numbered, persisted and replayable" do
      id = new_session()
      Agent.submit(id, "hello")
      BackendStub.await_turn()

      backend_sends(id, [
        {:started, %{}},
        {:event, :assistant_text, %{block_id: "b1", text: "hi there"}}
      ])

      {:ok, snapshot} = Agent.attach(id, 0)
      kinds = Enum.map(snapshot.events, & &1.kind)
      assert :user in kinds
      assert :assistant_text in kinds

      seqs = Enum.map(snapshot.events, & &1.seq)
      assert seqs == Enum.sort(seqs)
      assert snapshot.last_seq == List.last(seqs)

      # And they survive the process.
      assert Enum.any?(Store.read_events(id, 100), &(&1.kind == :assistant_text))
    end

    test "attaching with a seq returns only what was missed" do
      id = new_session()
      Agent.submit(id, "one")
      BackendStub.await_turn()
      {:ok, first} = Agent.attach(id, 0)

      backend_sends(id, [{:event, :assistant_text, %{block_id: "b1", text: "later"}}])

      {:ok, delta} = Agent.attach(id, first.last_seq)
      assert Enum.all?(delta.events, &(&1.seq > first.last_seq))
      assert Enum.any?(delta.events, &(&1.kind == :assistant_text))
    end

    test "deltas are broadcast but never persisted" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "hello")
      BackendStub.await_turn()

      backend_sends(id, [{:delta, %{block_id: "b1", type: :text, chunk: "hi"}}])

      assert_receive {:agent_delta, ^id, %{block_id: "b1", chunk: "hi"}}, 500
      # A client that missed it gets the authoritative event instead, so there
      # is nothing to replay.
      refute Enum.any?(Store.read_events(id, 100), &(&1.kind == :text))
    end

    test "deltas are numbered so a client can drop one it already applied" do
      # Not defensive: phoenix.js skips the leave push for a channel that has
      # not finished joining, so a mount-remount leaves a second channel alive
      # on the server and every delta is delivered twice. Events survived that
      # because `seq` deduplicated them; text deltas append, so a double
      # interleaved the output with itself.
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "hello")
      BackendStub.await_turn()

      backend_sends(id, [
        {:delta, %{block_id: "b1", type: :text, chunk: "one"}},
        {:delta, %{block_id: "b1", type: :text, chunk: "two"}}
      ])

      assert_receive {:agent_delta, ^id, %{chunk: "one", delta_seq: first}}, 500
      assert_receive {:agent_delta, ^id, %{chunk: "two", delta_seq: second}}, 500
      assert second > first
    end

    test "a failed turn is reported and ends the turn" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "go")
      BackendStub.await_turn()

      backend_sends(id, [{:ended, :failed, %{reason: "the app-server restarted mid-turn"}}])

      assert_receive {:agent_event, ^id, %{kind: :error, payload: %{message: message}}}, 500
      assert message =~ "restarted"
      assert Agent.info(id).status == :idle
    end

    test "a completed turn says so, then goes idle" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "go")
      BackendStub.await_turn()
      finish_turn(id, %{stop_reason: "end_turn"})

      assert_receive {:agent_event, ^id,
                      %{kind: :turn_done, payload: %{reason: :completed, stop_reason: "end_turn"}}},
                     500

      assert_receive {:agent_event, ^id, %{kind: :status, payload: %{status: :idle}}}, 500
      # Read back from disk with its reason intact.
      assert %{payload: %{reason: :completed}} =
               Enum.find(Store.read_events(id, 100), &(&1.kind == :turn_done))
    end

    test "an end with no turn running changes nothing" do
      # A backend process exiting between turns, or Codex's app-server
      # restarting under an idle session.
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      backend_sends(id, [{:ended, :failed, %{reason: "exited"}}])

      refute_receive {:agent_event, ^id, _}, 100
      assert %{status: :idle, turns: 0, unread: false} = Agent.info(id)
    end

    test "a turn the backend starts on its own is shown as it is" do
      # Claude Code runs a turn of its own for a steer that outlived a stop.
      id = new_session()
      backend_sends(id, [{:started, %{}}])
      assert Agent.info(id).status == :running

      finish_turn(id)
      assert %{status: :idle, turns: 1} = Agent.info(id)
    end

    test "a status event from the backend is not the session's status" do
      id = new_session()
      backend_sends(id, [{:event, :status, %{status: :running}}])
      assert Agent.info(id).status == :idle
      assert {:ok, %{events: []}} = Agent.attach(id, 0)
    end
  end

  describe "keeping the backend warm" do
    # Claude Code holds a ~275 MB process so later turns start in 0.02 s rather
    # than 6 s. Worth paying while someone works, pure waste once they leave.

    test "a finished turn schedules a release, and a new turn cancels it" do
      id = new_session()
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)

      Agent.submit(id, "go")
      BackendStub.await_turn()
      finish_turn(id)
      assert :sys.get_state(pid).release_timer != nil

      Agent.submit(id, "again")
      BackendStub.await_turn()
      # Releasing mid-turn would kill the process out from under it.
      assert :sys.get_state(pid).release_timer == nil
    end

    test "the timer firing releases the backend" do
      id = new_session()
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      Agent.submit(id, "go")
      BackendStub.await_turn()
      finish_turn(id)

      send(pid, :release_backend)
      assert_receive :stub_released, 500
    end

    test "a release that lands mid-turn is ignored" do
      # The timer can fire just as a turn starts; killing the process then would
      # abort work in flight.
      id = new_session()
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      Agent.submit(id, "go")
      BackendStub.await_turn()

      send(pid, :release_backend)
      refute_receive :stub_released, 200
      assert Agent.info(id).status == :starting
    end

    test "a stopped turn also releases eventually" do
      id = new_session()
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      Agent.submit(id, "go")
      BackendStub.await_turn()
      Agent.interrupt(id)
      assert :sys.get_state(pid).release_timer == nil

      backend_sends(id, [{:ended, :interrupted, %{}}])
      assert :sys.get_state(pid).release_timer != nil
    end

    test "a turn the backend starts on its own cancels the release" do
      id = new_session()
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      Agent.submit(id, "go")
      BackendStub.await_turn()
      finish_turn(id)

      backend_sends(id, [{:started, %{}}])
      assert :sys.get_state(pid).release_timer == nil
    end
  end

  describe "/reload" do
    # Loom's own command: every backend lets its process go so changed config
    # (settings, MCP servers, skills) is read on the next turn.

    test "is answered by loom and never reaches the backend" do
      id = new_session()

      assert {:ok, :reloaded} = Agent.submit(id, " /reload ")
      BackendStub.refute_turn()
      assert_receive :stub_released, 500

      {:ok, snapshot} = Agent.attach(id, 0)
      kinds = Enum.map(snapshot.events, & &1.kind)
      # The bubble is confirmed like any message's, then loom says what it did.
      assert [:user, :reload_requested] = kinds
      assert Agent.info(id).status == :idle
    end

    test "reaches every session, not just the one it was typed in" do
      a = new_session()
      _b = new_session()

      Agent.submit(a, "/reload")
      assert_receive :stub_released, 500
      assert_receive :stub_released, 500
    end

    test "a session mid-turn lets go only when its turn ends" do
      busy = new_session()
      Agent.submit(busy, "long job")
      BackendStub.await_turn()

      other = new_session()
      Agent.submit(other, "/reload")
      # `other` is idle and goes now; `busy` must not have its process killed.
      assert_receive :stub_released, 500
      refute_receive :stub_released, 200
      BackendStub.refute_steer()

      finish_turn(busy)
      assert_receive :stub_released, 500
    end

    test "only the whole message counts" do
      id = new_session()
      assert {:ok, :started} = Agent.submit(id, "please /reload when you can")
      assert BackendStub.await_turn() == "please /reload when you can"
    end
  end

  test "a message makes the session active and is announced at once" do
    id = new_session()
    Phoenix.PubSub.subscribe(Loom.PubSub, Agent.lobby_topic())
    created = Agent.info(id).last_active_at
    Process.sleep(5)

    Agent.submit(id, "/cron")
    assert_receive {:agent_summary, %{id: ^id, last_active_at: active}}, 500
    assert active > created
  end

  describe "/cron" do
    test "lists the scheduled jobs and never reaches the backend" do
      id = new_session()

      assert {:ok, :listed} = Agent.submit(id, "/cron")
      BackendStub.refute_turn()

      {:ok, snapshot} = Agent.attach(id, 0)
      assert [:user, :cron_jobs] = Enum.map(snapshot.events, & &1.kind)
      assert %{jobs: jobs} = List.last(snapshot.events).payload
      assert is_list(jobs)
    end
  end

  describe "usage" do
    test "comes from the backend's own report, latest wins" do
      # Context is a size, not a running total: each turn replaces it rather
      # than adding to it. See `Loom.Agent.Backend.ClaudeCode.context_of/1`.
      id = new_session()
      Agent.submit(id, "go")
      BackendStub.await_turn()

      finish_turn(id, %{
        context_tokens: 15_000,
        context_window: 258_400,
        usage: %{"output_tokens" => 7}
      })

      info = Agent.info(id)
      assert info.context_tokens == 15_000
      assert info.context_window == 258_400
      assert info.turns == 1

      Agent.submit(id, "again")
      BackendStub.await_turn()
      finish_turn(id, %{context_tokens: 21_000})

      info = Agent.info(id)
      assert info.context_tokens == 21_000
      # Carried over: a turn that does not report it has not changed it.
      assert info.context_window == 258_400
      assert info.turns == 2
    end
  end

  describe "status broadcasting" do
    test "a second device sees every transition" do
      # A phone that joins mid-turn learns the status from the snapshot; from
      # then on it only hears about changes as events.
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))

      Agent.submit(id, "go")
      BackendStub.await_turn()
      assert_receive {:agent_event, ^id, %{kind: :status, payload: %{status: :starting}}}, 500

      backend_sends(id, [{:started, %{}}])
      assert_receive {:agent_event, ^id, %{kind: :status, payload: %{status: :running}}}, 500

      finish_turn(id)
      assert_receive {:agent_event, ^id, %{kind: :status, payload: %{status: :idle}}}, 500
    end

    test "a status event carries the status alone" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      Agent.submit(id, "go")

      assert_receive {:agent_event, ^id, %{kind: :status, payload: payload}}, 500
      assert payload == %{status: :starting}
    end
  end

  describe "announcing turn ends" do
    # What `Loom.Push` notifies with: once a turn has completed or failed.
    test "carries the title and the turn's last reply" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
      Agent.submit(id, "weekly report")
      BackendStub.await_turn()

      backend_sends(id, [
        {:event, :assistant_text, %{block_id: "b1", text: "Looking."}},
        {:event, :assistant_text, %{block_id: "b2", text: "Done: 3 files."}}
      ])

      finish_turn(id)

      assert_receive {:turn_ended, ^id,
                      %{title: "weekly report", outcome: {:ok, "Done: 3 files."}}},
                     500
    end

    test "a failed turn carries the error, not the text before it" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
      Agent.submit(id, "go")
      BackendStub.await_turn()
      backend_sends(id, [{:event, :assistant_text, %{block_id: "b1", text: "Starting."}}])
      backend_sends(id, [{:ended, :failed, %{reason: "boom"}}])

      assert_receive {:turn_ended, ^id, %{outcome: {:error, "boom"}}}, 500
    end

    test "not on an interrupt" do
      id = new_session()
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
      Agent.submit(id, "go")
      BackendStub.await_turn()
      :ok = Agent.interrupt(id)
      backend_sends(id, [{:ended, :interrupted, %{}}])
      assert Agent.info(id).status == :idle
      refute_receive {:turn_ended, ^id, _}, 200
    end
  end

  describe "output files" do
    # What the agent left for the user is announced once per turn, from the
    # directory itself rather than from what the model said. See
    # `Loom.Agent.Output`.

    defp write_output(id, rel, content) do
      path = Path.join(Store.output_dir(id), rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    defp output_events(id) do
      {:ok, snapshot} = Agent.attach(id, 0)
      for %{kind: :output_files, payload: payload} <- snapshot.events, do: payload
    end

    test "the backend is told where to put them, and the directory exists" do
      id = new_session()
      instructions = BackendStub.last_meta()[:instructions]

      assert instructions =~ Store.output_dir(id)
      assert File.dir?(Store.output_dir(id))
    end

    test "a finished turn announces what it wrote, before the turn closes" do
      id = new_session()
      Agent.submit(id, "make a spreadsheet")
      BackendStub.await_turn()

      write_output(id, "report.xlsx", "xlsx")
      write_output(id, "charts/q3.png", "png")
      finish_turn(id)

      assert [%{files: files, more: 0, open: nil}] = output_events(id)
      assert Enum.map(files, & &1.path) == ["charts", "report.xlsx"]
      assert %{kind: "dir", files: 1, size: 3, updated: false} = hd(files)
      assert %{kind: "file", content_type: _, size: 4} = List.last(files)

      {:ok, snapshot} = Agent.attach(id, 0)
      kinds = Enum.map(snapshot.events, & &1.kind)

      assert Enum.find_index(kinds, &(&1 == :output_files)) <
               Enum.find_index(kinds, &(&1 == :turn_done))
    end

    test "an unchanged file is not announced again; a rewritten one is, as updated" do
      id = new_session()
      Agent.submit(id, "one")
      BackendStub.await_turn()
      write_output(id, "report.xlsx", "v1")
      finish_turn(id)

      Agent.submit(id, "nothing new")
      BackendStub.await_turn()
      finish_turn(id)
      assert length(output_events(id)) == 1

      Agent.submit(id, "again")
      BackendStub.await_turn()
      write_output(id, "report.xlsx", "version two")
      finish_turn(id)

      assert [_, %{files: [%{path: "report.xlsx", updated: true, size: 11}]}] = output_events(id)
    end

    test "hidden files and Office lock files are not deliverables" do
      id = new_session()
      Agent.submit(id, "go")
      BackendStub.await_turn()
      write_output(id, ".scratch", "x")
      write_output(id, "~$report.xlsx", "x")
      finish_turn(id)

      assert output_events(id) == []
    end

    test "a failed or interrupted turn still hands over what it wrote" do
      id = new_session()
      Agent.submit(id, "go")
      BackendStub.await_turn()
      write_output(id, "partial.csv", "a,b")
      backend_sends(id, [{:ended, :failed, %{reason: "boom"}}])
      assert [%{files: [%{path: "partial.csv"}]}] = output_events(id)

      Agent.submit(id, "again")
      BackendStub.await_turn()
      write_output(id, "half.csv", "a")
      backend_sends(id, [{:ended, :interrupted, %{}}])
      assert [_, %{files: [%{path: "half.csv"}]}] = output_events(id)
    end

    test "a restart does not re-announce files from before it" do
      id = new_session()
      write_output(id, "old.txt", "made before the restart")

      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000

      assert_eventually(fn ->
        match?([{new, _}] when new != pid, Registry.lookup(Loom.Agent.Registry, id))
      end)

      # And a resume is told too: an appended system prompt is not part of the
      # conversation the backend stores.
      assert BackendStub.last_meta()[:instructions] =~ Store.output_dir(id)

      Agent.submit(id, "go")
      BackendStub.await_turn()
      finish_turn(id)
      assert output_events(id) == []
    end
  end

  describe "info and the list" do
    test "are read without the process, so a busy session neither stalls nor drops out" do
      id = new_session()
      [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
      :sys.suspend(pid)

      try do
        {micros, list} = :timer.tc(&Agent.list_sessions/0)
        assert [%{id: ^id, status: :idle}] = list
        assert micros < 100_000
        assert %{id: ^id} = Agent.info(id)
      after
        :sys.resume(pid)
      end
    end

    test "follow what the session announces" do
      id = new_session()
      :ok = Agent.rename(id, "renamed")
      assert %{title: "renamed"} = Agent.info(id)
      assert [%{title: "renamed"}] = Agent.list_sessions()
    end
  end
end
