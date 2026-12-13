defmodule Loom.Agent.ModelsTest do
  @moduledoc "The node's one copy of every backend's model list."
  # Not async: the backend map is global config, and so is the server.
  use ExUnit.Case, async: false

  alias Loom.Agent.Models

  defmodule Stub do
    @moduledoc false
    # What `models/1` answers for a profile, set by the test; counts the asks.
    def put(profile, answer), do: :persistent_term.put({__MODULE__, profile}, answer)

    def asks(profile), do: :persistent_term.get({__MODULE__, profile, :asks}, 0)

    def installed?, do: :persistent_term.get({__MODULE__, :installed}, true)

    def models(profile) do
      :persistent_term.put({__MODULE__, profile, :asks}, asks(profile) + 1)

      case :persistent_term.get({__MODULE__, profile}, []) do
        {:sleep, ms, list} ->
          Process.sleep(ms)
          list

        :raise ->
          raise "boom"

        list ->
          list
      end
    end
  end

  @big [%{id: "big", label: "Big", default: true}]

  setup do
    previous = Application.get_env(:loom, Loom.Agent, [])
    Application.put_env(:loom, Loom.Agent, Keyword.put(previous, :backends, %{kiro: Stub}))

    on_exit(fn ->
      Application.put_env(:loom, Loom.Agent, previous)
      :persistent_term.erase({Stub, :installed})
    end)

    # Profiles nothing else uses, so the server's state from other tests is no matter.
    %{profile: "models-test-#{System.unique_integer([:positive])}"}
  end

  test "the first read waits for the fetch, later ones are served from memory", %{profile: p} do
    Stub.put(p, @big)
    assert Models.get(:kiro, p) == @big
    assert Models.get(:kiro, p) == @big
    assert Stub.asks(p) == 1
  end

  test "a slow engine holds up only the readers of its own key", %{profile: p} do
    fast = p <> "-fast"
    Stub.put(fast, @big)
    Models.get(:kiro, fast)
    Stub.put(p, {:sleep, 500, @big})

    slow = Task.async(fn -> Models.get(:kiro, p) end)
    Process.sleep(50)
    {micros, list} = :timer.tc(fn -> Models.get(:kiro, fast) end)
    assert list == @big
    assert micros < 100_000
    assert Task.await(slow) == @big
  end

  test "readers of one key share one fetch", %{profile: p} do
    Stub.put(p, {:sleep, 200, @big})

    results =
      1..5
      |> Enum.map(fn _ -> Task.async(fn -> Models.get(:kiro, p) end) end)
      |> Task.await_many()

    assert results == List.duplicate(@big, 5)
    assert Stub.asks(p) == 1
  end

  test "an empty answer keeps the list it had", %{profile: p} do
    Stub.put(p, @big)
    assert Models.get(:kiro, p) == @big
    Stub.put(p, [])
    # Fetch it again by hand: the stub's profile is not on disk, so not in a refresh.
    send(Models, {:fetched, %{{:kiro, p} => []}})
    assert Models.get(:kiro, p) == @big
  end

  test "an empty key stays empty until a reload, and a raise counts as empty", %{profile: p} do
    Stub.put(p, :raise)
    assert Models.get(:kiro, p) == []
    Stub.put(p, @big)
    assert Models.get(:kiro, p) == []
    Process.sleep(50)
    assert Models.get(:kiro, p) == []
    assert Stub.asks(p) == 1
  end

  test "a fetched list is read from the table, without the server", %{profile: p} do
    Stub.put(p, @big)
    assert Models.get(:kiro, p) == @big
    :sys.suspend(Models)

    try do
      assert Models.get(:kiro, p) == @big
    after
      :sys.resume(Models)
    end
  end

  test "an engine that is not installed is not asked, then or on later reads", %{profile: p} do
    :persistent_term.put({Stub, :installed}, false)
    Stub.put(p, @big)
    assert Models.get(:kiro, p) == []
    assert Models.get(:kiro, p) == []
    Process.sleep(50)
    assert Stub.asks(p) == 0
  end
end
