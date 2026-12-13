defmodule Loom.Agent.SessionModelTest do
  @moduledoc """
  QA acceptance tests for the Session state machine in
  `session-fsm/04-model.md`, black-box through the seam in `05-dev-design.md` §1.

  One test per cell of the 04 transition table (named after the cell), the
  invariants I1–I3, restore (S1) and release/reload (S2), and the event
  orders that motivated the rewrite. 04 `working` is `:running` on the wire
  (05 §1.1).

  The backend is `Loom.BackendStub`: the test speaks for the engine by sending
  `{:stub, out}` with the lifecycle tuples of 05 §1.5 (`{:started, _}`,
  `{:ended, reason, _}`, `{:undelivered, ref, msg}`).
  """
  # Not async: the stub has a fixed name and the backend map is global config.
  use ExUnit.Case, async: false

  alias Loom.Agent
  alias Loom.Agent.Store
  alias Loom.BackendStub

  setup do
    data_dir = Path.join(System.tmp_dir!(), "loom-model-#{System.unique_integer([:positive])}")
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

  # ── helpers ───────────────────────────────────────────────────────────────

  defp new_session do
    id = "a_m#{System.unique_integer([:positive])}"
    {:ok, _pid} = Agent.start_session(id, backend: :claude_code)
    id
  end

  defp pid_of(id) do
    [{pid, _}] = Registry.lookup(Loom.Agent.Registry, id)
    pid
  end

  # The engine speaks. A call afterwards guarantees the session handled it.
  defp backend_sends(id, out) do
    send(pid_of(id), {:stub, out})
    _ = :sys.get_state(pid_of(id))
    :ok
  end

  defp started(id), do: backend_sends(id, [{:started, %{}}])
  defp ended(id, reason, payload \\ %{}), do: backend_sends(id, [{:ended, reason, payload}])

  defp status(id), do: Agent.info(id).status

  defp last_seq(id) do
    {:ok, snapshot} = Agent.attach(id, 0)
    snapshot.last_seq
  end

  # Events after `seq`, as `{kind, payload}`.
  defp events_since(id, seq) do
    {:ok, snapshot} = Agent.attach(id, seq)
    for event <- snapshot.events, event.seq > seq, do: {event.kind, event.payload}
  end

  defp kinds_since(id, seq), do: Enum.map(events_since(id, seq), &elem(&1, 0))

  defp user_seq(id, text) do
    {:ok, snapshot} = Agent.attach(id, 0)

    snapshot.events
    |> Enum.filter(&(&1.kind == :user and &1.payload[:text] == text))
    |> List.last()
    |> Map.fetch!(:seq)
  end

  # A session with a turn in `state` (:starting or :running).
  defp busy(state, text \\ "a long job") do
    id = new_session()
    assert {:ok, :started} = Agent.submit(id, text)
    assert BackendStub.await_turn() == text
    if state == :running, do: started(id)
    assert status(id) == state
    id
  end

  # No turn reaches the backend unless a user submitted it (I2).
  defp refute_backend_turn, do: BackendStub.refute_turn(50)

  defp assert_no_push(id), do: refute_receive({:turn_ended, ^id, _}, 50)

  # ── U1: the user submits ─────────────────────────────────────────────────

  describe "U1 user submits" do
    test "idle + U1 run_turn ok -> starting" do
      id = new_session()
      seq = last_seq(id)

      assert {:ok, :started} = Agent.submit(id, "do the thing")
      assert BackendStub.await_turn() == "do the thing"
      assert status(id) == :starting

      assert [{:user, %{text: "do the thing", status: :sent}}, {:status, %{status: :starting}}] =
               events_since(id, seq)
    end

    test "idle + U1 run_turn fails -> idle, error shown, message undelivered" do
      id = new_session()
      seq = last_seq(id)
      BackendStub.fail_next_turn()

      assert {:ok, :undelivered} = Agent.submit(id, "go")
      assert BackendStub.await_turn() == "go"
      assert status(id) == :idle

      user = user_seq(id, "go")

      assert [
               {:user, %{text: "go"}},
               {:error, %{message: message}},
               {:undelivered, %{seq: ^user, message: _}}
             ] = events_since(id, seq)

      assert message =~ "could not start the turn"
      assert message =~ "stub refused"
    end

    test "idle + U1 run_turn fails: the message is not kept for the next submit" do
      # 04: Session keeps no user messages. Nothing is merged into the next turn.
      id = new_session()
      BackendStub.fail_next_turn()
      Agent.submit(id, "first attempt")
      BackendStub.await_turn()

      assert {:ok, :started} = Agent.submit(id, "try again")
      assert BackendStub.await_turn() == "try again"
    end

    test "starting + U1 steer ok -> starting" do
      id = busy(:starting)
      seq = last_seq(id)

      assert {:ok, :steered} = Agent.submit(id, "and also this")
      assert BackendStub.await_steer() == "and also this"
      assert status(id) == :starting
      assert [{:user, %{text: "and also this", status: :sent}}] = events_since(id, seq)
      refute_backend_turn()
    end

    test "working + U1 steer ok -> working" do
      id = busy(:running)
      seq = last_seq(id)

      assert {:ok, :steered} = Agent.submit(id, "and also this")
      assert BackendStub.await_steer() == "and also this"
      assert status(id) == :running
      assert [{:user, %{text: "and also this"}}] = events_since(id, seq)
      refute_backend_turn()
    end

    test "starting + U1 steer refused -> starting, undelivered, never queued" do
      id = busy(:starting)
      seq = last_seq(id)
      BackendStub.fail_next_steer()

      assert {:ok, :undelivered} = Agent.submit(id, "late")
      assert status(id) == :starting

      user = user_seq(id, "late")

      assert [{:user, %{text: "late"}}, {:undelivered, %{seq: ^user, message: message}}] =
               events_since(id, seq)

      assert message =~ "stub refused to steer"
      refute_steer_and_turn()
    end

    test "working + U1 steer refused -> working, undelivered, never queued" do
      id = busy(:running)
      seq = last_seq(id)
      BackendStub.fail_next_steer()

      assert {:ok, :undelivered} = Agent.submit(id, "late")
      assert status(id) == :running
      assert :undelivered in kinds_since(id, seq)
      refute :status in kinds_since(id, seq)
      refute_steer_and_turn()
    end

    test "a refused steer is not retried, merged or sent when the turn ends" do
      # The old queue: "late beats lost". 04: no queue, no retry, no merge.
      id = busy(:running)
      BackendStub.fail_next_steer()
      Agent.submit(id, "parked?")

      ended(id, :completed)
      assert status(id) == :idle
      refute_backend_turn()

      assert {:ok, :started} = Agent.submit(id, "next")
      assert BackendStub.await_turn() == "next"
    end

    test "a refused steer leaves no queue in info or on disk" do
      id = busy(:running)
      BackendStub.fail_next_steer()
      Agent.submit(id, "late")

      info = Agent.info(id)
      refute Map.has_key?(info, :queue)
      refute Map.has_key?(info, :queued)
      {:ok, meta} = Store.read_meta(id)
      refute Map.has_key?(meta, :queue)
    end

    test "busy + async undelivered (Kiro) -> unchanged, the user message marked undelivered" do
      id = busy(:running)
      assert {:ok, :steered} = Agent.submit(id, "also this")
      BackendStub.await_steer()
      ref = user_seq(id, "also this")
      seq = last_seq(id)

      backend_sends(id, [{:undelivered, ref, "kiro refused the steer"}])

      assert status(id) == :running

      assert [{:undelivered, %{seq: ^ref, message: "kiro refused the steer"}}] =
               events_since(id, seq)

      refute_backend_turn()
    end

    test "there is no {:ok, :queued} and no drop_queued any more" do
      refute function_exported?(Agent, :drop_queued, 2)
    end
  end

  defp refute_steer_and_turn do
    BackendStub.refute_steer(50)
    BackendStub.refute_turn(50)
  end

  # ── U2: the user presses stop ────────────────────────────────────────────

  describe "U2 user interrupts" do
    test "starting + U2 interrupt -> starting, forwarded to the adapter" do
      id = busy(:starting)
      seq = last_seq(id)

      assert :ok = Agent.interrupt(id)
      assert_receive :stub_interrupt, 500
      assert status(id) == :starting
      # Session announces nothing on the backend's behalf.
      assert events_since(id, seq) == []
      assert Agent.info(id).turns == 0
    end

    test "working + U2 interrupt -> working, forwarded to the adapter" do
      id = busy(:running)
      seq = last_seq(id)

      assert :ok = Agent.interrupt(id)
      assert_receive :stub_interrupt, 500
      assert status(id) == :running
      assert events_since(id, seq) == []
      assert_no_push(id)
    end

    test "idle + U2 interrupt -> idle, no-op" do
      id = new_session()
      seq = last_seq(id)

      assert :ok = Agent.interrupt(id)
      refute_receive :stub_interrupt, 50
      assert status(id) == :idle
      assert events_since(id, seq) == []
    end

    test "busy + U2 interrupt refused by the adapter -> unchanged, error returned" do
      # QA assumption: `fail_next_interrupt/0` is the stub API in 05 §1.5.
      id = busy(:running)
      BackendStub.fail_next_interrupt()

      assert {:error, _} = Agent.interrupt(id)
      assert status(id) == :running
    end

    test "U2 does not schedule a release: only an end does" do
      id = busy(:running)
      Agent.interrupt(id)
      assert :sys.get_state(pid_of(id)).release_timer == nil
    end
  end

  # ── B1: the backend says a turn started ──────────────────────────────────

  describe "B1 backend started" do
    test "idle + B1 started -> working (CC resumes on its own after a stop)" do
      id = new_session()
      seq = last_seq(id)

      started(id)

      assert status(id) == :running
      assert [{:status, %{status: :running}}] = events_since(id, seq)
      refute_backend_turn()
    end

    test "starting + B1 started -> working" do
      id = busy(:starting)
      seq = last_seq(id)

      started(id)

      assert status(id) == :running
      assert [{:status, %{status: :running}}] = events_since(id, seq)
    end

    test "working + B1 started -> working, no event" do
      id = busy(:running)
      seq = last_seq(id)

      started(id)

      assert status(id) == :running
      assert events_since(id, seq) == []
    end

    test "idle + B1 started cancels a pending release" do
      id = busy(:running)
      ended(id, :completed)
      assert :sys.get_state(pid_of(id)).release_timer != nil

      started(id)
      assert :sys.get_state(pid_of(id)).release_timer == nil
    end
  end

  # ── B2: the backend says the turn ended ──────────────────────────────────

  describe "B2 backend ended" do
    for from <- [:starting, :running] do
      test "#{from} + B2 ended completed -> idle: turn counted, pushed, unread" do
        Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
        id = busy(unquote(from), "weekly report")
        backend_sends(id, [{:event, :assistant_text, %{block_id: "b1", text: "Done."}}])
        seq = last_seq(id)

        ended(id, :completed, %{
          stop_reason: "end_turn",
          context_tokens: 9_000,
          context_window: 200_000,
          usage: %{"output_tokens" => 3}
        })

        assert status(id) == :idle

        assert [
                 {:turn_done,
                  %{reason: :completed, stop_reason: "end_turn", context_tokens: 9_000}},
                 {:status, %{status: :idle}}
               ] = events_since(id, seq)

        info = Agent.info(id)
        assert info.turns == 1
        assert info.unread
        assert info.context_tokens == 9_000
        assert info.context_window == 200_000

        assert_receive {:turn_ended, ^id, %{title: "weekly report", outcome: {:ok, "Done."}}},
                       500

        refute_backend_turn()
      end

      test "#{from} + B2 ended failed -> idle: error line, pushed, unread" do
        Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
        id = busy(unquote(from))
        seq = last_seq(id)

        ended(id, :failed, %{reason: "the app-server restarted mid-turn"})

        assert status(id) == :idle

        assert [
                 {:error, %{message: "the app-server restarted mid-turn"}},
                 {:turn_done, %{reason: :failed}},
                 {:status, %{status: :idle}}
               ] = events_since(id, seq)

        assert Agent.info(id).turns == 1
        assert Agent.info(id).unread

        assert_receive {:turn_ended, ^id,
                        %{outcome: {:error, "the app-server restarted mid-turn"}}},
                       500
      end

      test "#{from} + B2 ended interrupted -> idle: stopped line, not pushed, unread" do
        Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
        id = busy(unquote(from))
        seq = last_seq(id)

        ended(id, :interrupted)

        assert status(id) == :idle

        assert [{:turn_done, %{reason: :interrupted}}, {:status, %{status: :idle}}] =
                 events_since(id, seq)

        assert Agent.info(id).turns == 1
        assert Agent.info(id).unread
        assert_no_push(id)
      end
    end

    for reason <- [:completed, :failed, :interrupted] do
      test "idle + B2 ended #{reason} -> idle, only logged" do
        Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
        id = new_session()
        before = Agent.info(id)
        seq = last_seq(id)

        payload = if unquote(reason) == :failed, do: %{reason: "claude exited"}, else: %{}
        ended(id, unquote(reason), payload)

        info = Agent.info(id)
        assert info.status == :idle
        assert events_since(id, seq) == []
        assert info.turns == before.turns
        assert info.unread == before.unread
        assert_no_push(id)
        refute_backend_turn()
      end
    end

    test "every busy -> idle reschedules the release timer, for every reason" do
      for reason <- [:completed, :failed, :interrupted] do
        id = busy(:running)
        assert :sys.get_state(pid_of(id)).release_timer == nil
        ended(id, reason, %{reason: "x"})
        assert :sys.get_state(pid_of(id)).release_timer != nil, "no release after #{reason}"
      end
    end

    test "a failed or interrupted turn still hands over the files it wrote" do
      for reason <- [:failed, :interrupted] do
        id = busy(:running)
        path = Path.join(Store.output_dir(id), "partial-#{reason}.csv")
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "a,b")
        seq = last_seq(id)

        ended(id, reason, %{reason: "x"})

        kinds = kinds_since(id, seq)
        assert :output_files in kinds

        assert Enum.find_index(kinds, &(&1 == :output_files)) <
                 Enum.find_index(kinds, &(&1 == :turn_done))
      end
    end

    test "the push carries the last reply of this turn, not of an earlier one" do
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
      id = busy(:running)
      backend_sends(id, [{:event, :assistant_text, %{block_id: "a", text: "first turn"}}])
      ended(id, :completed)
      assert_receive {:turn_ended, ^id, %{outcome: {:ok, "first turn"}}}, 500

      Agent.submit(id, "again")
      BackendStub.await_turn()
      ended(id, :completed)
      assert_receive {:turn_ended, ^id, %{outcome: {:ok, nil}}}, 500
    end
  end

  # ── B3: content ──────────────────────────────────────────────────────────

  describe "B3 content" do
    for state <- [:idle, :starting, :running] do
      test "#{state} + B3 content -> #{state}, shown as usual" do
        id = if unquote(state) == :idle, do: new_session(), else: busy(unquote(state))
        Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
        seq = last_seq(id)

        backend_sends(id, [
          {:event, :tool_use, %{id: "t1", name: "shell", input: %{}}},
          {:delta, %{block_id: "b1", type: :text, chunk: "hi"}}
        ])

        assert status(id) == unquote(state)
        assert [{:tool_use, %{id: "t1"}}] = events_since(id, seq)
        assert_receive {:agent_delta, ^id, %{chunk: "hi"}}, 500
      end
    end

    test "an adapter's own {:event, :status, _} is dropped, not broadcast" do
      id = busy(:starting)
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.topic(id))
      seq = last_seq(id)

      backend_sends(id, [{:event, :status, %{status: :running}}])

      assert status(id) == :starting
      assert events_since(id, seq) == []
      refute_receive {:agent_event, ^id, %{kind: :status}}, 50
    end
  end

  # ── the orders that motivated this ───────────────────────────────────────

  describe "orderings" do
    test "interrupt during starting, then a late start, then the end -> idle" do
      # CC cold start: control_response, system/init 1.35 s, aborted result
      # 1.37 s (02-dev-review D1a).
      id = busy(:starting)
      Agent.interrupt(id)
      assert_receive :stub_interrupt, 500

      started(id)
      assert status(id) == :running

      ended(id, :interrupted)
      assert status(id) == :idle
      assert Agent.info(id).turns == 1
      refute_backend_turn()
    end

    test "interrupt during starting, the adapter reports the end with no start -> idle" do
      # ACP: the prompt never went out, the adapter reports the end itself.
      id = busy(:starting)
      Agent.interrupt(id)
      ended(id, :interrupted)

      assert status(id) == :idle
      assert Agent.info(id).turns == 1
    end

    test "interrupt then a start that arrives after the end -> working until its own end" do
      # CC after a stop: the aborted result, then init 5 ms later for a steer
      # still in the engine's queue (probe/claude_code interrupt-r1 L43-L44).
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
      id = busy(:running)
      Agent.submit(id, "after that, say STEERED")
      BackendStub.await_steer()

      Agent.interrupt(id)
      ended(id, :interrupted)
      assert status(id) == :idle
      assert_no_push(id)

      # idle + started: shown as it is, two turns.
      started(id)
      assert status(id) == :running
      backend_sends(id, [{:event, :assistant_text, %{block_id: "x", text: "STEERED"}}])
      ended(id, :completed)

      assert status(id) == :idle
      assert Agent.info(id).turns == 2
      assert_receive {:turn_ended, ^id, %{outcome: {:ok, "STEERED"}}}, 500
      refute_backend_turn()
    end

    test "an end arriving while idle changes nothing" do
      id = busy(:running)
      ended(id, :completed)
      %{turns: turns, seq: seq} = Agent.info(id)

      ended(id, :interrupted)
      ended(id, :failed, %{reason: "claude exited"})

      assert %{status: :idle, turns: ^turns} = Agent.info(id)
      assert events_since(id, seq) == []
    end

    test "two ends for one turn count one turn" do
      id = busy(:running)
      ended(id, :interrupted)
      ended(id, :completed)
      assert Agent.info(id).turns == 1
    end

    test "steer then stop: whatever happens to the steer, nothing is said about it" do
      # 04: best effort; no notice either way.
      id = busy(:running)
      Agent.submit(id, "also this")
      BackendStub.await_steer()
      seq = last_seq(id)

      Agent.interrupt(id)
      ended(id, :interrupted)

      refute :undelivered in kinds_since(id, seq)
    end

    test "nothing ever starts a turn except a user submit" do
      Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
      id = new_session()

      # Every kind of end, from every state, with every refused input on the way.
      BackendStub.fail_next_turn()
      Agent.submit(id, "refused")
      assert BackendStub.await_turn() == "refused"
      refute_backend_turn()

      ended(id, :completed)
      started(id)
      ended(id, :failed, %{reason: "x"})
      refute_backend_turn()

      Agent.submit(id, "go")
      assert BackendStub.await_turn() == "go"
      BackendStub.fail_next_steer()
      Agent.submit(id, "refused steer")
      Agent.interrupt(id)
      ended(id, :interrupted)
      refute_backend_turn()

      Agent.submit(id, "/reload")
      refute_backend_turn()

      Agent.stop_session(id)
      {:ok, _} = Agent.restore_session(id)
      refute_backend_turn()
    end

    test "every status change is exactly one :status event, and nothing else is one" do
      id = new_session()
      seq = last_seq(id)

      Agent.submit(id, "go")
      BackendStub.await_turn()
      started(id)
      started(id)
      Agent.interrupt(id)
      backend_sends(id, [{:event, :thinking, %{text: "hmm"}}])
      ended(id, :interrupted)
      ended(id, :completed)

      statuses = for {:status, %{status: s} = p} <- events_since(id, seq), do: {s, map_size(p)}
      assert statuses == [{:starting, 1}, {:running, 1}, {:idle, 1}]
    end

    test ":interrupted is never a status, anywhere" do
      id = busy(:running)
      Agent.interrupt(id)
      refute status(id) == :interrupted
      ended(id, :interrupted)

      {:ok, snapshot} = Agent.attach(id, 0)

      refute Enum.any?(
               snapshot.events,
               &(&1.kind == :status and &1.payload.status == :interrupted)
             )

      {:ok, meta} = Store.read_meta(id)
      refute meta.status == "interrupted"
    end
  end

  # ── I1–I3 ────────────────────────────────────────────────────────────────

  describe "invariants" do
    test "I1: busy exactly while a turn is open (started or submitted) and not ended" do
      id = new_session()
      refute status(id) in [:starting, :running]
      Agent.submit(id, "go")
      BackendStub.await_turn()
      assert status(id) in [:starting, :running]
      Agent.interrupt(id)
      assert status(id) in [:starting, :running]
      started(id)
      assert status(id) in [:starting, :running]
      ended(id, :interrupted)
      refute status(id) in [:starting, :running]
    end

    test "I3: one end out of any state leaves the session idle" do
      for setup <- [:starting, :running, :interrupted_starting, :interrupted_running] do
        id =
          case setup do
            :starting -> busy(:starting)
            :running -> busy(:running)
            :interrupted_starting -> busy(:starting) |> tap(&Agent.interrupt/1)
            :interrupted_running -> busy(:running) |> tap(&Agent.interrupt/1)
          end

        ended(id, :interrupted)
        assert status(id) == :idle, "stuck after #{setup}"
      end
    end
  end

  # ── S1: restore ──────────────────────────────────────────────────────────

  describe "S1 restore" do
    for on_disk <- ["starting", "running"] do
      test "S1 restore: #{on_disk} on disk -> idle, 'stopped by a restart' line" do
        Phoenix.PubSub.subscribe(Loom.PubSub, Agent.turns_topic())
        id = busy(:running)
        stop_and_wait(id)
        {:ok, meta} = Store.read_meta(id)
        Store.write_meta(id, %{meta | status: unquote(on_disk)})
        seq = meta.seq

        {:ok, _} = Agent.restore_session(id)

        info = Agent.info(id)
        assert info.status == :idle

        assert [{:turn_done, %{reason: :restarted}}, {:status, %{status: :idle}}] =
                 id |> events_since(seq) |> Enum.filter(&(elem(&1, 0) in [:turn_done, :status]))

        assert info.turns == 1
        assert info.unread
        assert_no_push(id)
        refute_backend_turn()
      end
    end

    test "S1 restore: a clean stop mid-turn writes the status as it is" do
      id = busy(:starting)
      stop_and_wait(id)
      assert {:ok, %{status: "starting"}} = Store.read_meta(id)
    end

    test "S1 restore: a clean stop and a crash take the same path" do
      clean = busy(:running)
      stop_and_wait(clean)
      {:ok, _} = Agent.restore_session(clean)

      crashed = busy(:running)
      crash(crashed)

      for id <- [clean, crashed] do
        assert_eventually(fn -> status(id) == :idle end)
        {:ok, snapshot} = Agent.attach(id, 0)
        assert Enum.count(snapshot.events, &(&1.kind == :turn_done)) == 1

        assert Enum.any?(
                 snapshot.events,
                 &(&1.kind == :turn_done and &1.payload.reason == :restarted)
               )
      end

      refute_backend_turn()
    end

    test "S1 restore: the reason reads back from disk as an atom" do
      id = busy(:running)
      stop_and_wait(id)
      {:ok, _} = Agent.restore_session(id)

      assert Enum.any?(
               Store.read_events(id, 100),
               &(&1.kind == :turn_done and &1.payload.reason == :restarted)
             )
    end

    test "S1 restore: idle on disk -> idle, nothing written" do
      id = new_session()
      stop_and_wait(id)
      {:ok, meta} = Store.read_meta(id)

      {:ok, _} = Agent.restore_session(id)

      assert status(id) == :idle
      assert events_since(id, meta.seq) == []
    end

    test "S1 restore: legacy 'interrupted' with a queue -> idle, queue dropped, nothing sent" do
      id = new_session()
      stop_and_wait(id)
      {:ok, meta} = Store.read_meta(id)
      Store.write_meta(id, meta |> Map.put(:status, "interrupted") |> Map.put(:queue, ["parked"]))

      {:ok, _} = Agent.restore_session(id)

      assert status(id) == :idle
      assert events_since(id, meta.seq) == []
      refute Map.has_key?(Agent.info(id), :queue)
      refute_backend_turn()

      # Gone from disk at the next header write.
      :ok = Agent.rename(id, "renamed")
      {:ok, meta} = Store.read_meta(id)
      refute Map.has_key?(meta, :queue)
    end

    test "S1 restore: a turn_done without a reason (old data) reads as completed" do
      id = busy(:running)
      ended(id, :completed)
      stop_and_wait(id)

      path = Path.join(Store.session_dir(id), "events.jsonl")

      legacy =
        path
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(fn line ->
          case Jason.decode!(line) do
            %{"kind" => "turn_done", "payload" => p} = e ->
              Jason.encode!(%{e | "payload" => Map.delete(p, "reason")})

            _ ->
              line
          end
        end)

      File.write!(path, Enum.join(legacy, "\n") <> "\n")

      assert Enum.any?(
               Store.read_events(id, 100),
               &(&1.kind == :turn_done and &1.payload[:reason] in [nil, :completed])
             )

      # QA assumption: 05 §1.3 "视为 :completed" is about meaning, so either the
      # decoded payload says :completed or carries no reason; restore must work.
      assert {:ok, _} = Agent.restore_session(id)
    end
  end

  # ── S2: release / reload ─────────────────────────────────────────────────

  describe "S2 release and reload" do
    test "idle + S2 release timer -> idle, backend released" do
      id = busy(:running)
      ended(id, :completed)

      send(pid_of(id), :release_backend)
      assert_receive :stub_released, 500
      assert status(id) == :idle
    end

    test "idle + S2 reload -> idle, backend released at once" do
      id = new_session()
      assert {:ok, :reloaded} = Agent.submit(id, "/reload")
      assert_receive :stub_released, 500
      assert status(id) == :idle
      refute_backend_turn()
    end

    for state <- [:starting, :running] do
      test "#{state} + S2 reload -> #{state}, released only after the turn ends" do
        busy = busy(unquote(state))
        other = new_session()
        Agent.submit(other, "/reload")
        # `other` is idle and goes now.
        assert_receive :stub_released, 500
        refute_receive :stub_released, 100
        assert status(busy) == unquote(state)

        ended(busy, :interrupted)
        assert_receive :stub_released, 500
        refute_backend_turn()
      end
    end

    test "busy + S2 release timer is ignored" do
      id = busy(:running)
      send(pid_of(id), :release_backend)
      refute_receive :stub_released, 100
      assert status(id) == :running
    end
  end

  # ── randomized ───────────────────────────────────────────────────────────

  describe "random sequences" do
    @tag timeout: 30_000
    test "I1, I2, I3 and the table hold after every step of random input" do
      seed = String.to_integer(System.get_env("QA_FSM_SEED") || "#{:erlang.phash2(make_ref())}")
      :rand.seed(:exsss, {seed, seed, seed})
      started_at = System.monotonic_time(:millisecond)

      try do
        for run <- 1..12 do
          id = new_session()
          model = %{status: :idle, turns: 0}

          Enum.reduce(1..25, model, fn step, model ->
            input = random_input(model)
            model = apply_input(id, input, model)
            check(id, model, run, step, input)
            model
          end)
          |> then(fn model ->
            # I3: one end from whatever state the run left.
            model = apply_input(id, {:ended, :interrupted}, model)
            check(id, model, run, :final, {:ended, :interrupted})
          end)

          Agent.stop_session(id)
        end
      rescue
        e in ExUnit.AssertionError ->
          reraise %{e | message: "QA_FSM_SEED=#{seed}: " <> (e.message || "")}, __STACKTRACE__
      end

      elapsed = System.monotonic_time(:millisecond) - started_at
      assert elapsed < 2_000, "QA_FSM_SEED=#{seed}: took #{elapsed} ms"
    end
  end

  @inputs [
    :submit_ok,
    :submit_fail,
    :interrupt,
    :started,
    {:ended, :completed},
    {:ended, :failed},
    {:ended, :interrupted},
    :content
  ]

  defp random_input(_model), do: Enum.random(@inputs)

  # The 04 table, as a reference model. Asserts on the way what the stub saw.
  defp apply_input(id, :submit_ok, model) do
    case model.status do
      :idle ->
        assert {:ok, :started} = Agent.submit(id, "u")
        assert_received {:stub_turn, "u"}
        %{model | status: :starting}

      _ ->
        assert {:ok, :steered} = Agent.submit(id, "u")
        assert_received {:stub_steer, "u"}
        model
    end
  end

  defp apply_input(id, :submit_fail, model) do
    case model.status do
      :idle ->
        BackendStub.fail_next_turn()
        assert {:ok, :undelivered} = Agent.submit(id, "u")
        assert_received {:stub_turn, "u"}
        model

      _ ->
        BackendStub.fail_next_steer()
        assert {:ok, :undelivered} = Agent.submit(id, "u")
        model
    end
  end

  defp apply_input(id, :interrupt, model) do
    assert :ok = Agent.interrupt(id)

    if model.status == :idle,
      do: refute_received(:stub_interrupt),
      else: assert_received(:stub_interrupt)

    model
  end

  defp apply_input(id, :started, model) do
    started(id)
    %{model | status: :running}
  end

  defp apply_input(id, {:ended, reason}, model) do
    ended(id, reason, %{reason: "r"})

    case model.status do
      :idle -> model
      _ -> %{model | status: :idle, turns: model.turns + 1}
    end
  end

  defp apply_input(id, :content, model) do
    backend_sends(id, [{:event, :thinking, %{text: "t"}}])
    model
  end

  defp check(id, model, run, step, input) do
    info = Agent.info(id)
    where = "run #{run} step #{step} after #{inspect(input)}"

    assert info.status == model.status, "#{where}: status #{info.status}, model #{model.status}"
    assert info.turns == model.turns, "#{where}: turns #{info.turns}, model #{model.turns}"
    # I2: nothing reached the backend that this step did not ask for.
    refute_received {:stub_turn, _}, "#{where}: a turn started without a submit"
    refute_received {:stub_steer, _}, "#{where}: a steer went out without a submit"
  end

  # ── plumbing ─────────────────────────────────────────────────────────────

  defp stop_and_wait(id) do
    :ok = Agent.stop_session(id)
    assert_eventually(fn -> not Agent.exists?(id) end)
  end

  defp crash(id) do
    pid = pid_of(id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000

    assert_eventually(fn ->
      match?([{new, _}] when new != pid, Registry.lookup(Loom.Agent.Registry, id))
    end)
  end

  defp assert_eventually(fun, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn -> if fun.(), do: :ok, else: Process.sleep(20) end)
    |> Enum.find(&(&1 == :ok or System.monotonic_time(:millisecond) > deadline))
    |> case do
      :ok -> :ok
      _ -> flunk("condition never became true")
    end
  end
end
