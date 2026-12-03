defmodule Loom.Agent.Backend.KiroContractTest do
  @moduledoc """
  QA: the Kiro ACP adapter against `session-fsm/04-model.md` C1–C4 and the
  tuples of `05-dev-design.md` §1.6, replaying `kiro-cli acp` 3.3.0 recorded by
  `probe/kiro/` (fixtures in `test/fixtures/session_fsm/kiro/`), handshake
  included.

  The handle's port is a `cat`: what the adapter writes comes back and is
  checked, and the probe's request ids are re-addressed to the adapter's own
  (`Loom.ProtocolReplay.replay_rpc/5`).
  """
  use ExUnit.Case, async: true

  alias Loom.Agent.Backend.Kiro
  alias Loom.ProtocolReplay, as: R

  @steer_ref 42

  setup do
    port = R.echo_port()
    on_exit(fn -> R.close(port) end)
    {:ok, port: port}
  end

  # A fresh process with the prompt waiting for the handshake, as in
  # kiro_test.exs `booting/1`, on the echo port.
  defp booting(port, prompt) do
    {:ok, handle} = Kiro.resume("a_qa", %{})

    Map.merge(handle, %{
      port: port,
      phase: :initializing,
      next_id: 2,
      requests: %{1 => :initialize},
      pending: {:prompt, prompt}
    })
  end

  defp prompt_text(records) do
    Enum.find_value(records, fn
      %{"dir" => ">>", "msg" => %{"method" => "session/prompt", "params" => p}} ->
        p["prompt"] |> List.first() |> Map.fetch!("text")

      _ ->
        nil
    end)
  end

  @actions %{
    {"_session/steer", 1} => &__MODULE__.steer_action/2,
    {"session/cancel", 1} => &__MODULE__.cancel_action/2
  }

  def steer_action(handle, %{"msg" => %{"params" => %{"message" => text}}}) do
    {:ok, handle} = Kiro.steer(handle, text, @steer_ref)
    handle
  end

  def cancel_action(handle, _record) do
    {:ok, handle} = Kiro.interrupt(handle)
    handle
  end

  defp replay(port, records, actions \\ @actions) do
    records = Enum.reject(records, &(&1["msg"]["method"] == "initialize"))
    R.replay_rpc(Kiro, booting(port, prompt_text(records)), port, records, actions)
  end

  defp src?(record, line), do: String.ends_with?(record["src"], ":#{line}")
  defp step_at(replay, line), do: R.step_index(replay, &src?(&1, line))

  defp kiro_kind(record), do: get_in(record, ["msg", "params", "update", "_meta", "kiro", "kind"])

  defp writes_of(replay, method), do: Enum.filter(replay.writes, &(&1["method"] == method))

  defp lifecycle(replay), do: replay |> R.outs() |> Enum.filter(&R.lifecycle?/1)

  defp assert_start_contract(replay) do
    starts = R.where(replay, &match?({:started, _}, &1))
    assert [{start, _}] = starts, "one prompt, one start: #{inspect(starts)}"
    # Not from the handshake: the session/new reply is not a start (C2).
    assert start > step_at(replay, 11)
    # Not from a prompt reply, and no later than the engine's turn_start.
    refute R.reply?(Enum.at(replay.steps, start).record)
    assert start <= R.step_index(replay, &(kiro_kind(&1) == "turn_start"))
    start
  end

  describe "C1 after an interrupt, an end with reason interrupted" do
    test "cancel mid-tool: the cancelled reply is the end (probe gapint-r1 L39-L47)", %{
      port: port
    } do
      replay = replay(port, R.load("kiro/gapint-r1.jsonl"))

      assert [_] = writes_of(replay, "session/cancel")
      assert [{i, {:ended, :interrupted, _}}] = R.where(replay, &match?({:ended, _, _}, &1))
      assert i == step_at(replay, 47)
      # The dropped steer is not reported (04: best effort, no notice).
      refute Enum.any?(R.outs(replay), &match?({:undelivered, _, _}, &1))
      # Nothing resent after the stop.
      assert [_] = writes_of(replay, "session/prompt")
    end

    test "stopped while starting: the prompt never goes out and the adapter reports the end",
         %{port: port} do
      records = R.load("kiro/gapint-r1.jsonl")
      handle = booting(port, prompt_text(records))

      {:ok, handle} = Kiro.interrupt(handle)

      # 05 §1.6: exactly one message to the owner, decoded into the end.
      assert {:ok, message} = R.owner_message(port, 500),
             "the adapter did not report the end of a turn it stopped while starting"

      assert R.owner_message(port, 50) == :none

      assert {:ok, handle, [{:ended, :interrupted, %{}}]} = Kiro.decode(handle, message)

      handshake =
        records
        |> Enum.reject(&(&1["msg"]["method"] == "initialize"))
        |> Enum.take_while(&(not src?(&1, 19)))

      replay = R.replay_rpc(Kiro, handle, port, handshake)

      assert writes_of(replay, "session/prompt") == []
      assert lifecycle(replay) == []
    end

    test "a live update after the cancel is still a start; the cancelled reply still the end",
         %{port: port} do
      # The 63ada60 guard is gone (C4): the adapter translates, the Session
      # decides. gapint-r1 with the cancel moved to right after the prompt and
      # the steer left out.
      records = R.load("kiro/gapint-r1.jsonl")
      cancel = Enum.find(records, &(&1["msg"]["method"] == "session/cancel"))

      records =
        records
        |> Enum.reject(&(&1 == cancel or &1["msg"]["method"] == "_session/steer"))
        |> Enum.flat_map(&if(src?(&1, 19), do: [&1, cancel], else: [&1]))

      replay = replay(port, records)

      assert [:started, {:ended, :interrupted}] =
               Enum.map(lifecycle(replay), fn
                 {:started, _} -> :started
                 {:ended, r, _} -> {:ended, r}
               end)
    end
  end

  describe "C2 a start only from a live update of the current prompt" do
    test "handshake replies are not a start; one start per prompt (probe gap-r1)", %{port: port} do
      replay = replay(port, R.load("kiro/gap-r1.jsonl"))
      assert_start_contract(replay)
      assert Enum.filter(R.outs(replay), &R.forbidden?/1) == []
    end

    test "the same holds with a cancel (probe gapint-r1)", %{port: port} do
      replay = replay(port, R.load("kiro/gapint-r1.jsonl"))
      assert_start_contract(replay)
    end

    test "a turn with no update before its reply ends without a start" do
      # QA assumption: 04 C2 "prompt 的回复只表示结束，不表示开始" — the
      # adapter does not invent a start to precede the end; the Session's
      # starting + B2 cell covers it.
      {:ok, handle} = Kiro.resume("a_qa", %{kiro_session_id: "sess_x"})

      handle =
        Map.merge(handle, %{
          port: :fake_port,
          phase: :ready,
          prompt_id: 7,
          requests: %{7 => :prompt}
        })

      line =
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "result" => %{"stopReason" => "end_turn"}})

      assert {:ok, _h, out} = Kiro.decode(handle, {:fake_port, {:data, line <> "\n"}})
      assert [{:ended, :completed, _}] = Enum.filter(out, &R.lifecycle?/1)
      refute Enum.any?(out, &match?({:started, _}, &1))
    end
  end

  describe "C3 steering" do
    test "a steer goes out as _session/steer and joins the turn (probe gap-r1)", %{port: port} do
      replay = replay(port, R.load("kiro/gap-r1.jsonl"))

      assert [steer] = writes_of(replay, "_session/steer")
      assert steer["params"]["message"] =~ "BANANA"
      assert [{_, {:ended, :completed, _}}] = R.where(replay, &match?({:ended, _, _}, &1))
      assert [_] = writes_of(replay, "session/prompt")
      refute Enum.any?(R.outs(replay), &match?({:undelivered, _, _}, &1))
    end

    test "a steer the engine never injected is not resent as a new prompt", %{port: port} do
      # kiro.md note B: the old leftover resend doubled the message, because
      # the engine keeps the steer for the next prompt itself. gap-r1 without
      # its steering_injected / steering_cleared frames.
      records =
        R.load("kiro/gap-r1.jsonl")
        |> Enum.reject(&(kiro_kind(&1) in ["steering_injected", "steering_cleared"]))

      replay = replay(port, records)

      assert [_] = writes_of(replay, "session/prompt")
      assert [{_, {:ended, :completed, _}}] = R.where(replay, &match?({:ended, _, _}, &1))
    end

    test "a steer the engine refuses reaches the Session as undelivered, by its ref", %{
      port: port
    } do
      # No probe run had the engine refuse a steer; the error shape is the one
      # kiro_test.exs uses for a refused request (-32603).
      records =
        R.load("kiro/gap-r1.jsonl")
        |> Enum.reject(
          &(kiro_kind(&1) in ["steering_queued", "steering_injected", "steering_cleared"])
        )
        |> Enum.map(fn record ->
          if src?(record, 38),
            do: %{
              record
              | "msg" => %{
                  "jsonrpc" => "2.0",
                  "id" => 5,
                  "error" => %{
                    "code" => -32603,
                    "message" => "Internal error",
                    "data" => "steer rejected"
                  }
                }
            },
            else: record
        end)

      replay = replay(port, records)

      assert [{i, {:undelivered, @steer_ref, message}}] =
               R.where(replay, &match?({:undelivered, _, _}, &1))

      assert is_binary(message)
      assert i == step_at(replay, 38)
      assert [{_, {:ended, :completed, _}}] = R.where(replay, &match?({:ended, _, _}, &1))
    end

    test "with no turn, a steer is refused synchronously" do
      {:ok, handle} = Kiro.resume("a_qa", %{kiro_session_id: "sess_x"})
      handle = Map.merge(handle, %{port: :fake_port, phase: :ready, prompt_id: nil})
      assert {:error, _} = Kiro.steer(handle, "late", 1)
    end

    test "typed while starting, it goes out with the prompt", %{port: port} do
      records = R.load("kiro/gap-r1.jsonl") |> Enum.reject(&(&1["msg"]["method"] == "initialize"))
      handle = booting(port, prompt_text(records))
      {:ok, handle} = Kiro.steer(handle, "and this", 3)

      replay = R.replay_rpc(Kiro, handle, port, Enum.take_while(records, &(not src?(&1, 20))))

      assert [prompt] = writes_of(replay, "session/prompt")
      assert Jason.encode!(prompt) =~ "and this"
    end
  end

  describe "C4 nothing swallowed, no timers" do
    test "a cancelled reply is reported even with no interrupt asked for", %{port: port} do
      records =
        R.load("kiro/gapint-r1.jsonl")
        |> Enum.reject(&(&1["msg"]["method"] in ["session/cancel", "_session/steer"]))

      replay =
        R.replay_rpc(
          Kiro,
          booting(port, prompt_text(records)),
          port,
          Enum.reject(records, &(&1["msg"]["method"] == "initialize"))
        )

      assert [{_, {:ended, :interrupted, _}}] = R.where(replay, &match?({:ended, _, _}, &1))
    end

    @tag timeout: 30_000
    test "an unanswered cancel kills nothing: no timer fires within 10 s", %{port: port} do
      # The 10 s cancel kill is gone (C4). Waiting it out is the only
      # black-box check.
      records =
        R.load("kiro/gapint-r1.jsonl")
        |> Enum.reject(&(&1["msg"]["method"] == "initialize"))
        |> Enum.take_while(&(not src?(&1, 36)))

      replay = R.replay_rpc(Kiro, booting(port, prompt_text(records)), port, records)
      {:ok, handle} = Kiro.interrupt(replay.handle)
      assert [_] = R.written(port) |> Enum.filter(&(&1["method"] == "session/cancel"))

      assert R.owner_message(port, 10_500) == :none
      assert Port.info(port) != nil
      assert handle.port == port
    end
  end
end
