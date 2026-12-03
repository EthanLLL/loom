defmodule Loom.Agent.StoreReadTest do
  @moduledoc """
  Reading a transcript back by position: the tail a session restores, and
  pages either side of a seq. Lines are made long enough that every read
  crosses chunk boundaries, seqs skip as they do after an unclean stop, and
  the last line is torn as a crash mid-append leaves it.
  """
  use ExUnit.Case, async: false

  alias Loom.Agent.Store

  setup do
    data_dir =
      Path.join(System.tmp_dir!(), "loom-store-read-#{System.unique_integer([:positive])}")

    previous = Application.get_env(:loom, Loom.Agent, [])
    Application.put_env(:loom, Loom.Agent, Keyword.put(previous, :data_dir, data_dir))

    on_exit(fn ->
      Application.put_env(:loom, Loom.Agent, previous)
      File.rm_rf(data_dir)
    end)

    # 1..600 without the multiples of 7, some lines tens of kilobytes long.
    seqs = for seq <- 1..600, rem(seq, 7) != 0, do: seq
    id = "a_read"
    dir = Path.join(data_dir, id)
    File.mkdir_p!(dir)

    body =
      Enum.map(seqs, fn seq ->
        text = String.duplicate("x", if(rem(seq, 50) == 0, do: 70_000, else: rem(seq, 300)))

        Jason.encode!(%{seq: seq, at: seq, kind: "assistant_text", payload: %{text: text}}) <>
          "\n"
      end)

    File.write!(Path.join(dir, "events.jsonl"), [body, ~s({"seq":601,"at":1,"ki)])
    {:ok, id: id, seqs: seqs}
  end

  defp seqs_of(events), do: Enum.map(events, & &1.seq)

  test "the tail, newest first, without the torn line", %{id: id, seqs: seqs} do
    assert seqs_of(Store.read_events(id, 100)) == seqs |> Enum.take(-100) |> Enum.reverse()
    assert seqs_of(Store.read_events(id, 10_000)) == Enum.reverse(seqs)
    assert [%{kind: :assistant_text, payload: %{text: _}} | _] = Store.read_events(id, 1)
  end

  test "a page before a seq, and whether there is more", %{id: id, seqs: seqs} do
    {events, more} = Store.events_before(id, 300, 40)
    assert seqs_of(events) == seqs |> Enum.filter(&(&1 < 300)) |> Enum.take(-40)
    assert more

    # A seq that is not there pages from where it would be.
    assert {events, true} = Store.events_before(id, 301, 3)
    assert seqs_of(events) == [298, 299, 300]

    assert {events, false} = Store.events_before(id, 5, 40)
    assert seqs_of(events) == [1, 2, 3, 4]
    assert Store.events_before(id, 1, 40) == {[], false}
  end

  test "a page from a seq, and whether there is more", %{id: id, seqs: seqs} do
    {events, more} = Store.events_from(id, 250, 40)
    assert seqs_of(events) == seqs |> Enum.filter(&(&1 >= 250)) |> Enum.take(40)
    assert more

    assert {events, true} = Store.events_from(id, 49, 2)
    assert seqs_of(events) == [50, 51]

    {events, false} = Store.events_from(id, 590, 40)
    assert List.last(seqs_of(events)) == 600
    assert Store.events_from(id, 10_000, 40) == {[], false}
  end

  test "every seq is found", %{id: id, seqs: seqs} do
    for seq <- seqs do
      assert {[%{seq: ^seq}], _} = Store.events_from(id, seq, 1)
    end
  end

  test "a session with no transcript reads as empty" do
    assert Store.read_events("a_none", 10) == []
    assert Store.events_before("a_none", 10, 10) == {[], false}
    assert Store.events_from("a_none", 10, 10) == {[], false}
  end
end
