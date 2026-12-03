defmodule Loom.ProtocolReplay do
  @moduledoc """
  QA harness for the adapter contract tests (`04-model.md` C1–C5): replays
  protocol recorded off the real engines into an adapter's `decode/2`.

  Fixtures live in `test/fixtures/session_fsm/<backend>/*.jsonl`, extracted from
  `session-fsm/probe/` by `session-fsm/qa/extract_fixtures.py`. One record per
  line: `src` (probe log and line), `t` (ms), `dir` (`"<<"` from the engine,
  `">>"` written by the probe), `msg` (the JSON), `repaired` (the probe logger
  cut the line at 1500 chars; the complete top-level keys are kept).

  What the adapter writes is observed, not assumed: the handle's port is a
  `cat`, so every line the adapter writes comes back to the test process. A
  marker line written after each step tells where the adapter's writes end.
  """

  @root Path.expand("../fixtures/session_fsm", __DIR__)

  def load(name) do
    @root |> Path.join(name) |> File.stream!() |> Enum.map(&Jason.decode!/1)
  end

  def engine?(%{"dir" => dir}), do: dir == "<<"

  @doc "A JSON-RPC response: an id and no method."
  def reply?(%{"msg" => msg}), do: reply_msg?(msg)
  def reply_msg?(msg), do: is_map_key(msg, "id") and not is_map_key(msg, "method")

  @doc "A port that echoes whatever the adapter writes back to the caller."
  def echo_port do
    Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
  end

  def close(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  @doc "Every JSON line written to `port` since the last call, in order."
  def written(port) do
    if Port.info(port) == nil do
      []
    else
      marker = ~s({"qa_marker":#{System.unique_integer([:positive])}})
      Port.command(port, marker <> "\n")
      collect(port, marker, "")
    end
  end

  defp collect(port, marker, buffer) do
    receive do
      {^port, {:data, data}} ->
        buffer = buffer <> data

        case String.split(buffer, marker, parts: 2) do
          [before, _] ->
            before
            |> String.split("\n", trim: true)
            |> Enum.flat_map(fn line ->
              case Jason.decode(line) do
                {:ok, msg} -> [msg]
                _ -> []
              end
            end)

          [_] ->
            collect(port, marker, buffer)
        end
    after
      2_000 -> raise "the echo port went quiet"
    end
  end

  @doc """
  Feed `records` to `mod.decode/2` through the echo `port`.

  Engine lines are fed as `{port, {:data, line}}`. A probe write (`">>"`) is a
  client action when `actions` has `{method, nth}` for it (nth counts writes of
  that method, from 1): the function gets the handle and the record and returns
  the new handle. Every probe write is paired, by method and in order, with
  what the adapter itself wrote, so the engine's replies can be re-addressed to
  the adapter's request ids, and `remap` strings (Kiro's steer `messageId`)
  rewritten.

  Returns `%{handle, steps: [%{record, out}], writes: [msg]}`, where each step
  is one engine line and the out it produced.
  """
  def replay_rpc(mod, handle, port, records, actions \\ %{}) do
    state = %{
      handle: handle,
      ids: %{},
      strings: %{},
      pending: written(port),
      writes: [],
      steps: [],
      counts: %{}
    }

    state = %{state | writes: state.pending}

    state =
      Enum.reduce(records, state, fn record, state ->
        if engine?(record),
          do: feed_rpc(mod, port, record, state),
          else: act(port, record, actions, state)
      end)

    %{handle: state.handle, steps: Enum.reverse(state.steps), writes: state.writes}
  end

  defp act(port, %{"msg" => msg} = record, actions, state) do
    method = msg["method"]
    nth = Map.get(state.counts, method, 0) + 1
    state = %{state | counts: Map.put(state.counts, method, nth)}

    state =
      case Map.fetch(actions, {method, nth}) do
        {:ok, fun} -> %{state | handle: fun.(state.handle, record)}
        :error -> state
      end

    state = absorb_writes(port, state)

    case Enum.split_while(state.pending, &(&1["method"] != method)) do
      {_, []} ->
        state

      {before, [ours | rest]} ->
        ids = if msg["id"], do: Map.put(state.ids, msg["id"], ours["id"]), else: state.ids

        strings =
          case {get_in(msg, ["params", "messageId"]), get_in(ours, ["params", "messageId"])} do
            {theirs, mine} when is_binary(theirs) and is_binary(mine) ->
              Map.put(state.strings, theirs, mine)

            _ ->
              state.strings
          end

        %{state | pending: before ++ rest, ids: ids, strings: strings}
    end
  end

  defp feed_rpc(mod, port, %{"msg" => msg} = record, state) do
    msg =
      if reply_msg?(msg),
        do: Map.update!(msg, "id", &Map.get(state.ids, &1, &1)),
        else: msg

    line =
      Enum.reduce(state.strings, Jason.encode!(msg), fn {theirs, mine}, line ->
        String.replace(line, theirs, mine)
      end)

    {handle, out} =
      case mod.decode(state.handle, {port, {:data, line <> "\n"}}) do
        {:ok, handle, out} -> {handle, out}
        :ignore -> {state.handle, []}
      end

    state = absorb_writes(port, %{state | handle: handle})
    %{state | steps: [%{record: record, out: out} | state.steps]}
  end

  defp absorb_writes(port, state) do
    new = written(port)
    %{state | pending: state.pending ++ new, writes: state.writes ++ new}
  end

  @doc """
  The next message to the owner that is not the echo port's data: what an
  adapter sends itself (a self-reported end, a timer).
  """
  def owner_message(port, timeout) do
    receive do
      msg when not (is_tuple(msg) and tuple_size(msg) == 2 and elem(msg, 0) == port) ->
        {:ok, msg}
    after
      timeout -> :none
    end
  end

  @doc "Every out tuple of a replay, in order."
  def outs(%{steps: steps}), do: Enum.flat_map(steps, & &1.out)

  @doc "`{step_index, tuple}` for every out tuple matching `pred`."
  def where(%{steps: steps}, pred) do
    for {%{out: out}, i} <- Enum.with_index(steps), tuple <- out, pred.(tuple), do: {i, tuple}
  end

  @doc "The index of the first step whose record matches `pred`."
  def step_index(%{steps: steps}, pred) do
    Enum.find_index(steps, &pred.(&1.record))
  end

  def lifecycle?(tuple) do
    match?({:started, _}, tuple) or match?({:ended, _, _}, tuple) or
      match?({:undelivered, _, _}, tuple)
  end

  @doc "Out tuples 05 §1.6 forbids an adapter to produce."
  def forbidden?(tuple) do
    match?({:event, :status, _}, tuple) or match?({:event, :turn_done, _}, tuple) or
      match?({:event, :turn_failed, _}, tuple)
  end

  @doc "A content tuple (B3)."
  def content?(tuple), do: match?({:event, _, _}, tuple) or match?({:delta, _}, tuple)
end
