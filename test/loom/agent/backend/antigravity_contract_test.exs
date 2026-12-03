defmodule Loom.Agent.Backend.AntigravityContractTest do
  @moduledoc """
  QA: the Antigravity ACP adapter against `session-fsm/04-model.md` C1–C4 and
  the tuples of `05-dev-design.md` §1.6, replaying `agy acp` 1.5.21 recorded by
  `probe/antigravity/` (fixtures in `test/fixtures/session_fsm/antigravity/`),
  from the session/new reply on.

  The handle's port is a `cat`: what the adapter writes comes back and is
  checked, and the probe's request ids are re-addressed to the adapter's own.
  """
  use ExUnit.Case, async: true

  alias Loom.Agent.Backend.Antigravity
  alias Loom.ProtocolReplay, as: R

  @steer_ref 42

  setup do
    port = R.echo_port()
    on_exit(fn -> R.close(port) end)
    {:ok, port: port}
  end

  # Opening a new conversation with the prompt waiting, on the probe's model,
  # as in antigravity_test.exs `booting/2`.
  defp booting(port, prompt) do
    {:ok, handle} = Antigravity.resume("a_qa", %{agy_session_id: "unused"})

    Map.merge(handle, %{
      port: port,
      phase: :opening,
      session_id: nil,
      requests: %{2 => :new},
      next_id: 3,
      pending: prompt,
      model: "gemini-4-neon-low"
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

  # The probe's second session/prompt is Loom's steer (antigravity.md).
  @actions %{
    {"session/prompt", 2} => &__MODULE__.steer_action/2,
    {"session/cancel", 1} => &__MODULE__.cancel_action/2
  }

  def steer_action(handle, %{"msg" => %{"params" => %{"prompt" => [%{"text" => text} | _]}}}) do
    {:ok, handle} = Antigravity.steer(handle, text, @steer_ref)
    handle
  end

  def cancel_action(handle, _record) do
    {:ok, handle} = Antigravity.interrupt(handle)
    handle
  end

  # From the session/new reply (L4) on.
  defp from_open(records), do: Enum.drop_while(records, &(not src?(&1, 4)))

  defp replay(port, records, actions \\ @actions) do
    R.replay_rpc(
      Antigravity,
      booting(port, prompt_text(records)),
      port,
      from_open(records),
      actions
    )
  end

  defp src?(record, line), do: String.ends_with?(record["src"], ":#{line}")
  defp step_at(replay, line), do: R.step_index(replay, &src?(&1, line))
  defp writes_of(replay, method), do: Enum.filter(replay.writes, &(&1["method"] == method))
  defp lifecycle(replay), do: replay |> R.outs() |> Enum.filter(&R.lifecycle?/1)

  defp ends(replay), do: R.where(replay, &match?({:ended, _, _}, &1))

  defp assert_start_contract(replay) do
    starts = R.where(replay, &match?({:started, _}, &1))
    assert [{first, _} | _] = starts, "no start at all"
    # Not from the session/new reply, nor from any prompt reply.
    assert first > step_at(replay, 4)

    for {i, _} <- starts do
      refute R.reply?(Enum.at(replay.steps, i).record), "a reply was taken for a start"
    end

    # Before any content of the turn.
    case R.where(replay, &R.content?/1) do
      [{content, _} | _] -> assert first <= content
      [] -> :ok
    end
  end

  describe "C1 after an interrupt, an end with reason interrupted" do
    test "steer then cancel: the steer prompt's cancelled reply is the end (probe int-r1 L17-L19)",
         %{port: port} do
      replay = replay(port, R.load("antigravity/int-r1.jsonl"))

      assert [_] = writes_of(replay, "session/cancel")
      assert [{i, {:ended, :interrupted, _}}] = ends(replay)
      assert i == step_at(replay, 19)
    end

    test "stopped while starting: the prompt never goes out and the adapter reports the end",
         %{port: port} do
      records = R.load("antigravity/int-r1.jsonl")
      handle = booting(port, prompt_text(records))

      {:ok, handle} = Antigravity.interrupt(handle)

      assert {:ok, message} = R.owner_message(port, 500),
             "the adapter did not report the end of a turn it stopped while starting"

      assert R.owner_message(port, 50) == :none

      assert {:ok, handle, [{:ended, :interrupted, %{}}]} = Antigravity.decode(handle, message)

      opening = records |> from_open() |> Enum.take_while(&(not src?(&1, 8)))
      replay = R.replay_rpc(Antigravity, handle, port, opening)

      assert writes_of(replay, "session/prompt") == []
      assert lifecycle(replay) == []
    end
  end

  describe "C2 a start only from a live update of the current prompt" do
    test "the session/new reply is not a start (it is today)", %{port: port} do
      records = R.load("antigravity/gap-r2.jsonl") |> from_open() |> Enum.take(1)
      replay = R.replay_rpc(Antigravity, booting(port, "hi"), port, records)
      assert lifecycle(replay) == []
    end

    test "starts come from updates, before the content (probe gap-r2)", %{port: port} do
      replay = replay(port, R.load("antigravity/gap-r2.jsonl"))
      assert_start_contract(replay)
      assert Enum.filter(R.outs(replay), &R.forbidden?/1) == []
    end

    test "the same with a cancel (probe int-r1)", %{port: port} do
      replay = replay(port, R.load("antigravity/int-r1.jsonl"))
      assert_start_contract(replay)
      assert Enum.filter(R.outs(replay), &R.forbidden?/1) == []
    end
  end

  describe "C3 steering" do
    test "a steer is a second prompt; the old prompt's early end_turn is not the end (gap-r2 L16)",
         %{port: port} do
      replay = replay(port, R.load("antigravity/gap-r2.jsonl"))

      assert [_, steer] = writes_of(replay, "session/prompt")
      assert Jason.encode!(steer) =~ "BANANA"

      old = Enum.at(replay.steps, step_at(replay, 16))
      refute Enum.any?(old.out, &R.lifecycle?/1)

      assert [{i, {:ended, :completed, _}}] = ends(replay)
      assert i == step_at(replay, 20)
    end

    test "an error reply to the steer prompt is this turn's failed end", %{port: port} do
      records =
        R.load("antigravity/gap-r2.jsonl")
        |> Enum.map(fn record ->
          if src?(record, 20),
            do: %{
              record
              | "msg" => %{
                  "jsonrpc" => "2.0",
                  "id" => 5,
                  "error" => %{"code" => -32603, "message" => "quota exhausted"}
                }
            },
            else: record
        end)

      replay = replay(port, records)
      assert [{_, {:ended, :failed, %{reason: reason}}}] = ends(replay)
      assert reason =~ "quota exhausted"
    end

    test "with no turn, a steer is refused synchronously" do
      {:ok, handle} = Antigravity.resume("a_qa", %{agy_session_id: "s"})
      handle = Map.merge(handle, %{port: :fake_port, phase: :ready, prompt_id: nil})
      assert {:error, _} = Antigravity.steer(handle, "late", 1)
    end

    test "typed while starting, it goes out with the prompt", %{port: port} do
      records = R.load("antigravity/gap-r2.jsonl")
      handle = booting(port, prompt_text(records))
      {:ok, handle} = Antigravity.steer(handle, "and this", 3)

      opening = records |> from_open() |> Enum.take_while(&(not src?(&1, 8)))
      replay = R.replay_rpc(Antigravity, handle, port, opening)

      assert [prompt] = writes_of(replay, "session/prompt")
      assert Jason.encode!(prompt) =~ "and this"
    end
  end

  describe "C4 nothing swallowed, no timers" do
    test "a cancelled reply is reported even with no interrupt asked for", %{port: port} do
      records =
        R.load("antigravity/int-r1.jsonl")
        |> Enum.reject(&(&1["msg"]["method"] == "session/cancel"))

      replay = replay(port, records)
      assert [{_, {:ended, :interrupted, _}}] = ends(replay)
    end

    @tag timeout: 30_000
    test "an unanswered cancel kills nothing: no timer fires within 10 s", %{port: port} do
      records = R.load("antigravity/gap-r2.jsonl") |> Enum.take_while(&(not src?(&1, 15)))
      replay = replay(port, records)
      {:ok, handle} = Antigravity.interrupt(replay.handle)
      assert [_] = R.written(port) |> Enum.filter(&(&1["method"] == "session/cancel"))

      assert R.owner_message(port, 10_500) == :none
      assert handle.port == port
    end
  end
end
