defmodule Loom.Agent.Backend.ClaudeCodeContractTest do
  @moduledoc """
  QA: the Claude Code adapter against the contract in `session-fsm/04-model.md`
  (C1–C4) and the tuples of `05-dev-design.md` §1.6, replaying `claude` 2.1.300
  stream-json recorded by `probe/claude_code/` (fixtures in
  `test/fixtures/session_fsm/claude_code/`).

  The handle's port is a `cat`, so what the adapter writes to stdin comes back
  and is checked, and the engine's lines are fed as that port's data.
  """
  use ExUnit.Case, async: true

  alias Loom.Agent.Backend.ClaudeCode
  alias Loom.ProtocolReplay, as: R

  setup do
    port = R.echo_port()
    on_exit(fn -> R.close(port) end)
    {:ok, port: port}
  end

  # As in claude_code_test.exs, minus `interrupted?` (05 §1.6).
  defp handle(port, overrides \\ %{}) do
    Map.merge(
      %{
        session_id: "38ddb4fa-b9ef-4610-95ab-5b86b715d085",
        cwd: "/tmp",
        started?: true,
        booting: nil,
        port: port,
        os_pid: nil,
        message_id: nil,
        pending_blocks: [],
        buffer: "",
        tools: %{},
        next_control_id: 1,
        context_tokens: 0,
        context_window: nil,
        profile: nil,
        model: nil,
        live_model: nil
      },
      overrides
    )
  end

  defp feed(handle, msg) do
    case ClaudeCode.decode(handle, {handle.port, {:data, Jason.encode!(msg) <> "\n"}}) do
      {:ok, handle, out} -> {handle, out}
      :ignore -> {handle, []}
    end
  end

  # Replay a fixture. The probe's first user line is the prompt (run_turn), any
  # later one a steer, a control_request interrupt is interrupt/1.
  defp replay(handle, records) do
    {state, _} =
      Enum.reduce(records, {%{handle: handle, steps: [], writes: []}, 0}, fn
        %{"dir" => ">>", "msg" => msg} = record, {state, users} ->
          {h, users} =
            case msg do
              %{"type" => "user", "message" => %{"content" => text}} when users == 0 ->
                {:ok, h} = ClaudeCode.run_turn(state.handle, text)
                {h, 1}

              %{"type" => "user", "message" => %{"content" => text}} ->
                {:ok, h} = ClaudeCode.steer(state.handle, text, users)
                {h, users + 1}

              %{"type" => "control_request", "request" => %{"subtype" => "interrupt"}} ->
                {:ok, h} = ClaudeCode.interrupt(state.handle)
                {h, users}
            end

          writes = R.written(h.port)
          {%{state | handle: h, writes: state.writes ++ [{record, writes}]}, users}

        %{"dir" => "<<", "msg" => msg} = record, {state, users} ->
          {h, out} = feed(state.handle, msg)
          {%{state | handle: h, steps: [%{record: record, out: out} | state.steps]}, users}
      end)

    %{handle: state.handle, steps: Enum.reverse(state.steps), writes: state.writes}
  end

  defp lifecycle(replay), do: replay |> R.outs() |> Enum.filter(&R.lifecycle?/1)

  defp shape({:started, _}), do: :started
  defp shape({:ended, reason, _}), do: {:ended, reason}
  defp shape({:undelivered, _, _}), do: :undelivered

  defp record(name, src_line) do
    Enum.find(R.load(name), &String.ends_with?(&1["src"], ":#{src_line}"))["msg"]
  end

  describe "C1 after an interrupt, an end with reason interrupted" do
    test "interrupt mid-tool: the aborted result is the end (probe interrupt-r1 L38-L43)", %{
      port: port
    } do
      replay = replay(handle(port), R.load("claude_code/interrupt-r1.jsonl"))

      # The interrupt really went to the engine.
      assert Enum.any?(replay.writes, fn {%{"msg" => m}, writes} ->
               m["type"] == "control_request" and
                 Enum.any?(writes, &(get_in(&1, ["request", "subtype"]) == "interrupt"))
             end)

      [aborted] =
        for %{record: %{"src" => src}, out: out} <- replay.steps,
            String.ends_with?(src, ":43"),
            do: out

      assert [{:ended, :interrupted, _}] = Enum.filter(aborted, &R.lifecycle?/1)
    end

    test "CC cold start: interrupt before system/init, the init and the aborted result follow",
         %{port: port} do
      # 02-dev-review D1a, `repro/cc_interrupt_cold.py cold`: prompt, interrupt
      # 0.2 s later, control_response 1.33 s, system/init 1.35 s, result
      # error_during_execution aborted_streaming 1.37 s. That run left no raw
      # log, so the lines are interrupt-r1's L39/L44/L43 with the terminal
      # reason the cold run reported.
      # QA assumption: "cold" is modelled as no init seen yet (started?: false);
      # the adapter's own boot buffering is not exercised without a real CLI.
      h = handle(port, %{started?: false})
      {:ok, h} = ClaudeCode.run_turn(h, "Reply with exactly: ONE")
      {:ok, h} = ClaudeCode.interrupt(h)

      assert Enum.any?(R.written(port), &(get_in(&1, ["request", "subtype"]) == "interrupt"))

      {h, ack} = feed(h, record("claude_code/interrupt-r1.jsonl", 39))
      {h, init} = feed(h, record("claude_code/interrupt-r1.jsonl", 44))

      result =
        record("claude_code/interrupt-r1.jsonl", 43)
        |> Map.merge(%{"terminal_reason" => "aborted_streaming", "stop_reason" => nil})

      {_h, done} = feed(h, result)

      assert ack == []
      assert [{:started, _}] = Enum.filter(init, &R.lifecycle?/1)
      assert [{:ended, :interrupted, _}] = Enum.filter(done, &R.lifecycle?/1)
    end
  end

  describe "C2 a start only from system/init" do
    test "every system/init is a start, and nothing else is (probe interrupt-r1)", %{port: port} do
      replay = replay(handle(port), R.load("claude_code/interrupt-r1.jsonl"))

      for {i, {:started, _}} <- R.where(replay, &match?({:started, _}, &1)) do
        assert Enum.at(replay.steps, i).record["msg"]["subtype"] == "init"
      end

      inits = Enum.count(replay.steps, &(&1.record["msg"]["subtype"] == "init"))
      assert inits == 2
      assert length(R.where(replay, &match?({:started, _}, &1))) == inits
    end

    test "CC continuing on its own after a stop is a second turn: start, end, start, end", %{
      port: port
    } do
      # interrupt-r1: the steer still in CC's queue runs 5 ms after the abort
      # (L43 result, L44 init, L85 result). 04: shown as two turns.
      replay = replay(handle(port), R.load("claude_code/interrupt-r1.jsonl"))

      assert Enum.map(lifecycle(replay), &shape/1) ==
               [:started, {:ended, :interrupted}, :started, {:ended, :completed}]
    end

    test "a steer that overflows the turn: two starts, two ends, one run_turn (probe nogap-r1)",
         %{port: port} do
      replay = replay(handle(port), R.load("claude_code/nogap-r1.jsonl"))

      assert Enum.map(lifecycle(replay), &shape/1) ==
               [:started, {:ended, :completed}, :started, {:ended, :completed}]
    end

    test "the prompt write is not a start; a status line is not a start", %{port: port} do
      {:ok, h} = ClaudeCode.run_turn(handle(port), "hello")
      {_h, out} = feed(h, %{"type" => "system", "subtype" => "status", "status" => "requesting"})
      refute Enum.any?(out, &R.lifecycle?/1)
    end
  end

  describe "C3 steering" do
    test "a steer is written to stdin and starts nothing (probe gap-r1)", %{port: port} do
      replay = replay(handle(port), R.load("claude_code/gap-r1.jsonl"))

      steer_writes =
        for {%{"msg" => %{"type" => "user"}}, writes} <- Enum.drop(replay.writes, 1),
            w <- writes,
            do: get_in(w, ["message", "content"])

      assert Enum.any?(steer_writes, &(is_binary(&1) and &1 =~ "STEERED"))
      assert Enum.map(lifecycle(replay), &shape/1) == [:started, {:ended, :completed}]
    end

    test "with no process, a steer is refused synchronously", %{port: port} do
      assert {:error, reason} = ClaudeCode.steer(handle(port, %{port: nil}), "late", 9)
      assert is_binary(reason)
    end
  end

  describe "C4 nothing swallowed" do
    test "an aborted result is an interrupted end whether or not we asked", %{port: port} do
      # No interrupt/1 before it: the adapter translates, it does not remember.
      {_h, out} = feed(handle(port), record("claude_code/interrupt-r1.jsonl", 43))
      assert [{:ended, :interrupted, _}] = Enum.filter(out, &R.lifecycle?/1)
    end

    test "aborted_streaming counts as interrupted regardless of is_error", %{port: port} do
      for is_error <- [true, false] do
        {_h, out} =
          feed(handle(port), %{
            "type" => "result",
            "subtype" => "error_during_execution",
            "is_error" => is_error,
            "terminal_reason" => "aborted_streaming",
            "usage" => %{}
          })

        assert [{:ended, :interrupted, _}] = Enum.filter(out, &R.lifecycle?/1)
      end
    end

    test "the second interrupt's result is reported as well, not eaten by a flag", %{port: port} do
      {:ok, h} = ClaudeCode.interrupt(handle(port))
      {h, first} = feed(h, record("claude_code/interrupt-r1.jsonl", 43))
      {:ok, h} = ClaudeCode.interrupt(h)
      {_h, second} = feed(h, record("claude_code/interrupt-r1.jsonl", 43))

      assert [{:ended, :interrupted, _}] = Enum.filter(first, &R.lifecycle?/1)
      assert [{:ended, :interrupted, _}] = Enum.filter(second, &R.lifecycle?/1)
    end

    test "a success result is completed, with usage and the context window", %{port: port} do
      {_h, out} = feed(handle(port), record("claude_code/interrupt-r1.jsonl", 85))

      assert [{:ended, :completed, %{stop_reason: "end_turn", context_window: 1_000_000} = p}] =
               Enum.filter(out, &R.lifecycle?/1)

      assert Map.has_key?(p, :usage)
      assert Map.has_key?(p, :context_tokens)
    end

    test "a result the API gave up on is failed, with its reason", %{port: port} do
      {_h, out} =
        feed(handle(port), %{
          "type" => "result",
          "subtype" => "success",
          "is_error" => true,
          "terminal_reason" => "api_error",
          "result" => "API Error: 503 Bedrock is unable to process your request.",
          "usage" => %{}
        })

      assert [{:ended, :failed, %{reason: "API Error: 503" <> _}}] =
               Enum.filter(out, &R.lifecycle?/1)
    end

    test "the process exiting on its own is a failed end", %{port: port} do
      h = handle(port)
      assert {:ok, _h, out} = ClaudeCode.decode(h, {port, {:exit_status, 1}})
      assert [{:ended, :failed, %{reason: reason}}] = Enum.filter(out, &R.lifecycle?/1)
      assert reason =~ "1"
    end

    test "a control_response is dropped", %{port: port} do
      assert {_h, []} = feed(handle(port), record("claude_code/interrupt-r1.jsonl", 39))
    end

    test "no fixture produces a lifecycle event the contract forbids", %{port: port} do
      for name <- ~w(interrupt-r1 nogap-r1 gap-r1) do
        replay = replay(handle(port), R.load("claude_code/#{name}.jsonl"))
        assert Enum.filter(R.outs(replay), &R.forbidden?/1) == [], name
      end
    end
  end
end
