defmodule Loom.Agent.Models do
  @moduledoc """
  The models every backend, on every profile, can be switched to: one list per
  `{kind, profile}` (nil for none), held in an ETS table for the whole node.

  Every list is asked of the engine, which is slow (Claude Code, Kiro and agy
  run a CLI, seconds each), so nobody else asks: the picker,
  `Session.set_model/2` and quick ask all read `get/2`, which reads the table
  and never waits on this process once a key is in it.

  The lists are fetched at boot and on `/reload` (`refetch/0`), and nowhere
  else: they only change when an engine is upgraded or a setting or profile
  changes, and each of those is followed by a reload or a restart. An engine
  whose CLI is not on this machine is skipped (`Backend.installed?/1`), its
  lists empty until a later boot or reload finds it. The shared Codex
  app-server asks for Codex's lists again whenever it (re)starts, since that is
  when its config is read.

  A fetch that comes back empty (engine down, network) keeps the list it had,
  or leaves the key empty until the next reload. A key never fetched (a profile added since the last reload) is fetched
  on its first read, which waits for it.
  """
  use GenServer

  require Logger

  alias Loom.Agent.{Backend, Profiles}

  @name __MODULE__
  @table __MODULE__
  # Per fetch; one that hangs is killed and counts as empty.
  @timeout :timer.seconds(30)
  @kinds [:claude_code, :codex, :kiro, :antigravity]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: @name)

  # Values in the table: the list, or `:absent` for an engine not installed.

  @doc "The list for `kind` on `profile`, `[]` if the engine offered none."
  def get(kind, profile \\ nil) do
    key = {kind, profile}

    case :ets.lookup(@table, key) do
      [{^key, :absent}] ->
        []

      [{^key, list}] ->
        list

      [] ->
        GenServer.call(@name, {:get, key}, @timeout + 1_000)
    end
  end

  @doc "Fetch every list now and return once they are in."
  def refresh, do: GenServer.call(@name, :refresh, :infinity)

  @doc """
  Fetch the lists of `kinds` (all by default) again in the background, as
  `/reload` asks: a changed setting, profile or engine reaches the picker.
  Nothing when fetching is off (tests), like the fetch at boot.
  """
  def refetch(kinds \\ @kinds), do: GenServer.cast(@name, {:refetch, kinds})

  @impl true
  def init(opts) do
    # Read by everyone, written only here.
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    # `waiting`: readers of keys being fetched, by key; `:all` for `refresh/0`.
    enabled = Keyword.get(opts, :enabled, true)
    state = %{fetching: MapSet.new(), waiting: %{}, enabled: enabled}
    {:ok, if(enabled, do: fetch(state, keys()), else: state)}
  end

  @impl true
  def handle_call({:get, key}, from, state) do
    case :ets.lookup(@table, key) do
      # Fetched between the reader's lookup and this call.
      [_] ->
        {:reply, get_or_empty(key), state}

      [] ->
        state = fetch(state, [key])

        if MapSet.member?(state.fetching, key),
          do: {:noreply, wait(state, key, from)},
          else: {:reply, get_or_empty(key), state}
    end
  end

  def handle_call(:refresh, from, state) do
    state = fetch(state, keys())

    if MapSet.size(state.fetching) == 0,
      do: {:reply, :ok, state},
      else: {:noreply, wait(state, :all, from)}
  end

  @impl true
  def handle_cast({:refetch, kinds}, %{enabled: true} = state),
    do: {:noreply, fetch(state, Enum.filter(keys(), fn {kind, _} -> kind in kinds end))}

  def handle_cast({:refetch, _kinds}, state), do: {:noreply, state}

  @impl true
  def handle_info({:fetched, results}, state) do
    for {key, list} <- results,
        list != [] or not listed?(key),
        do: :ets.insert(@table, {key, list})

    fetching = MapSet.difference(state.fetching, MapSet.new(Map.keys(results)))
    done = Map.keys(results) ++ if(MapSet.size(fetching) == 0, do: [:all], else: [])

    {waiting, ready} = Map.split(state.waiting, Map.keys(state.waiting) -- done)

    for {key, froms} <- ready,
        from <- froms,
        do: GenServer.reply(from, if(key == :all, do: :ok, else: get_or_empty(key)))

    {:noreply, %{state | fetching: fetching, waiting: waiting}}
  end

  defp get_or_empty(key) do
    case :ets.lookup(@table, key) do
      [{^key, list}] when is_list(list) -> list
      _ -> []
    end
  end

  defp listed?(key), do: get_or_empty(key) != []

  defp wait(state, key, from),
    do: update_in(state.waiting, &Map.update(&1, key, [from], fn fs -> [from | fs] end))

  defp keys do
    for(kind <- @kinds, do: {kind, nil}) ++
      for %{backend: kind, name: name} <- Profiles.list(), kind in @kinds, do: {kind, name}
  end

  # Keys already being fetched are not asked twice. Those of an engine not on
  # this machine are not asked at all, and read as empty meanwhile.
  defp fetch(state, keys) do
    {present, missing} =
      keys
      |> Enum.reject(&MapSet.member?(state.fetching, &1))
      |> Enum.split_with(fn {kind, _} -> Backend.installed?(kind) end)

    for {kind, _} = key <- missing do
      Logger.info("#{Backend.label(kind)}: not installed; no model list until a reload finds it")
      :ets.insert(@table, {key, :absent})
    end

    case present do
      [] ->
        state

      keys ->
        server = self()
        Task.start(fn -> send(server, {:fetched, run(keys)}) end)
        %{state | fetching: MapSet.union(state.fetching, MapSet.new(keys))}
    end
  end

  # A raise must not take the batch down: its keys would stay fetching forever.
  defp ask({kind, profile}) do
    Backend.impl(kind).models(profile)
  catch
    class, reason ->
      Logger.warning("#{Backend.label(kind)}: model list: #{inspect({class, reason})}")
      []
  end

  defp run(keys) do
    keys
    |> Task.async_stream(&ask/1,
      timeout: @timeout,
      on_timeout: :kill_task,
      max_concurrency: length(keys)
    )
    |> Enum.zip(keys)
    |> Map.new(fn
      {{:ok, list}, key} ->
        {key, list}

      {{:exit, reason}, {kind, _} = key} ->
        Logger.warning("#{Backend.label(kind)}: model list: #{inspect(reason)}")
        {key, []}
    end)
  end
end
