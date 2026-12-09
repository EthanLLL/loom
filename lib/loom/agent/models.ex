defmodule Loom.Agent.Models do
  @moduledoc """
  The models every backend, on every profile, can be switched to: one list per
  `{kind, profile}` (nil for none), held in memory for the whole node.

  Every list is asked of the engine, which is slow (Claude Code, Kiro and agy
  run a CLI, seconds each), so nobody else asks: the
  picker, `Session.set_model/2` and quick ask all read from here. The lists are
  fetched at boot and every 10 minutes after, in a task, so a read waits on an
  engine only for a key never fetched yet (the first read of it, or just after
  boot). A fetch that comes back empty (engine down, CLI
  missing) keeps the list it had; a key whose list is empty is fetched again
  on its next read, which gets the empty list meanwhile.
  """
  use GenServer

  require Logger

  alias Loom.Agent.{Backend, Profiles}

  @name __MODULE__
  @every :timer.minutes(10)
  # Per fetch; one that hangs is killed and counts as empty.
  @timeout :timer.seconds(30)
  @kinds [:claude_code, :codex, :kiro, :antigravity]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: @name)

  @doc "The list for `kind` on `profile`, `[]` if the engine offered none."
  def get(kind, profile \\ nil),
    do: GenServer.call(@name, {:get, {kind, profile}}, @timeout + 1_000)

  @doc "Fetch every list now and return once they are in."
  def refresh, do: GenServer.call(@name, :refresh, :infinity)

  @doc """
  Fetch every list again in the background, as `/reload` asks: a changed
  setting or profile reaches the picker without waiting for the next tick.
  Nothing when fetching is off (tests), like the ticks themselves.
  """
  def refetch, do: GenServer.cast(@name, :refetch)

  @impl true
  def init(opts) do
    # `waiting`: readers of keys never fetched, by key; `:all` for `refresh/0`.
    enabled = Keyword.get(opts, :enabled, true)
    state = %{lists: %{}, fetching: MapSet.new(), waiting: %{}, enabled: enabled}
    if enabled, do: send(self(), :tick)
    {:ok, state}
  end

  @impl true
  def handle_call({:get, key}, from, state) do
    case Map.fetch(state.lists, key) do
      {:ok, []} -> {:reply, [], fetch(state, [key])}
      {:ok, list} -> {:reply, list, state}
      :error -> {:noreply, state |> fetch([key]) |> wait(key, from)}
    end
  end

  def handle_call(:refresh, from, state) do
    {:noreply, state |> fetch(keys()) |> wait(:all, from)}
  end

  @impl true
  def handle_cast(:refetch, %{enabled: true} = state), do: {:noreply, fetch(state, keys())}
  def handle_cast(:refetch, state), do: {:noreply, state}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @every)
    {:noreply, fetch(state, keys())}
  end

  def handle_info({:fetched, results}, state) do
    lists =
      Enum.reduce(results, state.lists, fn {key, list}, lists ->
        if list == [], do: Map.put_new(lists, key, []), else: Map.put(lists, key, list)
      end)

    fetching = MapSet.difference(state.fetching, MapSet.new(Map.keys(results)))
    done = Map.keys(results) ++ if(MapSet.size(fetching) == 0, do: [:all], else: [])

    {waiting, ready} = Map.split(state.waiting, Map.keys(state.waiting) -- done)

    for {key, froms} <- ready,
        from <- froms,
        do: GenServer.reply(from, if(key == :all, do: :ok, else: lists[key]))

    {:noreply, %{state | lists: lists, fetching: fetching, waiting: waiting}}
  end

  defp wait(state, key, from),
    do: update_in(state.waiting, &Map.update(&1, key, [from], fn fs -> [from | fs] end))

  defp keys do
    for(kind <- @kinds, do: {kind, nil}) ++
      for %{backend: kind, name: name} <- Profiles.list(), kind in @kinds, do: {kind, name}
  end

  # Keys already being fetched are not asked twice.
  defp fetch(state, keys) do
    case Enum.reject(keys, &MapSet.member?(state.fetching, &1)) do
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
