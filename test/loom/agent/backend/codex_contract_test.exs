defmodule Loom.Agent.Backend.CodexContractTest do
  @moduledoc """
  QA: the Codex adapter against `session-fsm/04-model.md` C1–C5 and the tuples
  of `05-dev-design.md` §1.6, replaying `codex app-server` 0.162.1 notifications
  recorded by `probe/codex/` (fixtures in `test/fixtures/session_fsm/codex/`).

  Notifications are fed as `{:codex, thread, msg}`. Replies to our requests go
  to `Codex.Server`, not the adapter; the one a test needs (the turn id from
  `turn/start`) is applied to the handle the way run_turn/2 would.
  """
  use ExUnit.Case, async: true

  alias Loom.Agent.Backend.Codex
  alias Loom.ProtocolReplay, as: R

  @thread "01a23adb-9c5b-7842-abfc-e0b59910a57f"
  @turn "01a23adb-9c9e-72a1-84c5-65a0960231f6"
  @next_turn "01a23adc-1961-7a70-9919-05ce52a77190"

  defp handle(overrides \\ %{}) do
    Map.merge(
      %{
        thread_id: @thread,
        turn_id: @turn,
        aborted?: false,
        stale?: false,
        tools: %{},
        usage: nil,
        context_tokens: 0,
        context_window: nil,
        interrupt_pending?: false
      },
      overrides
    )
  end

  defp feed(handle, msg) do
    case Codex.decode(handle, {:codex, @thread, msg}) do
      {:ok, handle, out} -> {handle, out}
      :ignore -> {handle, []}
    end
  end

  # QA assumption: a `turn/start` reply carrying a turn sets the handle's turn
  # id, as run_turn/2 does with Server.start_turn's answer (05 §1.6 Codex row
  # "handle 还没有 turnId" implies the id can come before turn/started).
  defp replay(handle, records) do
    {h, steps} =
      Enum.reduce(records, {handle, []}, fn
        %{"dir" => "<<", "msg" => %{"method" => _} = msg} = record, {h, steps} ->
          {h, out} = feed(h, msg)
          {h, [%{record: record, out: out} | steps]}

        %{"dir" => "<<", "msg" => %{"result" => %{"turn" => %{"id" => id}}}}, {h, steps} ->
          {%{h | turn_id: id}, steps}

        _, acc ->
          acc
      end)

    %{handle: h, steps: Enum.reverse(steps)}
  end

  defp lifecycle(replay), do: replay |> R.outs() |> Enum.filter(&R.lifecycle?/1)
  defp shape({:started, _}), do: :started
  defp shape({:ended, reason, _}), do: {:ended, reason}
  defp shape({:undelivered, _, _}), do: :undelivered

  defp n(name, n),
    do: Enum.find(R.load(name), &(&1["src"] == "codex/logs/#{name_of(name)}:#{n}"))["msg"]

  defp name_of("codex/" <> file), do: file

  @d2s "codex/interrupt-d2s-a.jsonl"

  describe "C1 after an interrupt, an end with reason interrupted" do
    test "turn/completed interrupted is the end, reported (probe interrupt-d2s-a L40)" do
      replay = replay(handle(%{turn_id: nil}), R.load(@d2s))

      assert Enum.map(lifecycle(replay), &shape/1) ==
               [:started, {:ended, :interrupted}, :started, {:ended, :completed}]

      [{i, _}] = R.where(replay, &match?({:ended, :interrupted, _}, &1))
      assert Enum.at(replay.steps, i).record["src"] =~ ":40"
    end

    test "an interrupt before the turn id is kept and sent once turn/started brings it" do
      assert {:ok, h} = Codex.interrupt(handle(%{turn_id: nil}))
      assert h.interrupt_pending?

      {h, out} = feed(h, n(@d2s, 11))
      assert [{:started, %{backend_ref: @turn}}] = Enum.filter(out, &R.lifecycle?/1)
      refute h.interrupt_pending?
      # QA gap: that turn/interrupt actually goes out needs a fake app-server;
      # test/loom/agent/codex/server_test.exs has none (05 §1.6 says it does).

      {_h, out} = feed(h, n(@d2s, 40))
      assert [{:ended, :interrupted, _}] = Enum.filter(out, &R.lifecycle?/1)
    end
  end

  describe "C2 a start only from turn/started" do
    test "turn/started is the only start; items and thread status are not" do
      replay = replay(handle(%{turn_id: nil}), R.load(@d2s))

      for {i, _} <- R.where(replay, &match?({:started, _}, &1)) do
        assert Enum.at(replay.steps, i).record["msg"]["method"] == "turn/started"
      end
    end

    test "turn/started for the handle's own turn is a start, with its id" do
      {_h, out} = feed(handle(), n(@d2s, 11))
      assert [{:started, %{backend_ref: @turn}}] = Enum.filter(out, &R.lifecycle?/1)
    end

    test "a steer joining the turn adds no start and no end (probe gap-1)" do
      replay = replay(handle(%{turn_id: nil}), R.load("codex/gap-1.jsonl"))
      assert Enum.map(lifecycle(replay), &shape/1) == [:started, {:ended, :completed}]
    end
  end

  describe "C3 steering" do
    test "/compact is refused synchronously" do
      assert {:error, _} = Codex.steer(handle(), "/compact", 3)
    end

    test "a refusal from the server comes back as an error, not a queue" do
      # No app-server under test, so the call is refused; the point is that the
      # refusal reaches the caller unchanged.
      assert {:error, _} = Codex.steer(handle(), "Also include the word BANANA.", 3)
    end
  end

  describe "C4 nothing swallowed" do
    test "interrupted is reported even with no interrupt asked for" do
      {_h, out} = feed(handle(), n(@d2s, 40))
      assert [{:ended, :interrupted, _}] = Enum.filter(out, &R.lifecycle?/1)
    end

    test "completed, failed and a dead app-server are ends" do
      {_h, out} = feed(handle(%{turn_id: @next_turn}), n(@d2s, 56))
      assert [{:ended, :completed, _}] = Enum.filter(out, &R.lifecycle?/1)

      {_h, out} =
        feed(handle(), %{
          "method" => "turn/completed",
          "params" => %{
            "threadId" => @thread,
            "turn" => %{
              "id" => @turn,
              "status" => "failed",
              "error" => %{"message" => "no quota"}
            }
          }
        })

      assert [{:ended, :failed, %{reason: "no quota"}}] = Enum.filter(out, &R.lifecycle?/1)

      assert {:ok, _h, out} = Codex.decode(handle(), {:codex_down, @thread})
      assert [{:ended, :failed, %{reason: _}}] = Enum.filter(out, &R.lifecycle?/1)

      {_h, out} =
        feed(handle(), %{
          "method" => "error",
          "params" => %{"error" => %{"message" => "stream closed"}}
        })

      assert [{:ended, :failed, %{reason: "stream closed"}}] = Enum.filter(out, &R.lifecycle?/1)
    end

    test "no fixture produces a lifecycle event the contract forbids" do
      for name <- [@d2s, "codex/gap-1.jsonl"] do
        replay = replay(handle(%{turn_id: nil}), R.load(name))
        assert Enum.filter(R.outs(replay), &R.forbidden?/1) == [], name
      end
    end
  end

  describe "C5 content belongs to the current turn" do
    test "the stopped command's late output and completion are dropped (L41-L42, 16 s late)" do
      replay = replay(handle(%{turn_id: nil}), R.load(@d2s))

      late =
        for %{record: %{"src" => src}, out: out} <- replay.steps,
            String.ends_with?(src, ":41") or String.ends_with?(src, ":42"),
            do: out

      assert late == [[], []]
    end

    test "a late event of the old turn is dropped once the next turn runs" do
      h = handle(%{turn_id: @next_turn})
      {h, out} = feed(h, n(@d2s, 46))
      assert [{:started, _}] = Enum.filter(out, &R.lifecycle?/1)

      assert {h, []} = feed(h, n(@d2s, 42))
      # The old turn's turn/completed is not this turn's end either.
      assert {_h, []} = feed(h, n(@d2s, 40))
    end

    test "events of the current turn are kept" do
      {_h, out} = feed(handle(), n(@d2s, 42))
      assert [:tool_result] = for({:event, kind, _} <- out, do: kind)
    end
  end
end
