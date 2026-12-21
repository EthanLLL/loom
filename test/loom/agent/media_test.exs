defmodule Loom.Agent.MediaTest do
  @moduledoc """
  A session's files as its album's summary: what counts as one item, which
  picture is the cover, and that any change moves the revision.
  """
  use ExUnit.Case, async: false

  alias Loom.Agent.{Media, Output, Store}

  setup do
    data_dir = Path.join(System.tmp_dir!(), "loom-media-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:loom, Loom.Agent, [])
    Application.put_env(:loom, Loom.Agent, Keyword.put(previous, :data_dir, data_dir))

    on_exit(fn ->
      Application.put_env(:loom, Loom.Agent, previous)
      File.rm_rf(data_dir)
    end)

    id = "a_media"
    Output.ensure_dir(id)
    File.mkdir_p!(Store.files_dir(id))
    {:ok, id: id, out: Store.output_dir(id), files: Store.files_dir(id)}
  end

  defp put(dir, rel, mtime) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "x")
    File.touch!(path, mtime)
  end

  test "empty", %{id: id} do
    assert %{count: 0, cover: nil} = Media.summary(id)
  end

  test "a page directory is one item; the newest picture is the cover", %{
    id: id,
    out: out,
    files: files
  } do
    put(out, "site/index.html", 100)
    put(out, "site/img/a.png", 900)
    put(out, "shots/b.png", 300)
    put(out, "index.html", 50)
    put(files, "photo.jpg", 400)
    put(files, "notes.txt", 999)

    # site (1) + shots/b.png + index.html + photo.jpg + notes.txt
    assert %{count: 5, cover: %{section: "files", path: "photo.jpg", mtime: 400}} =
             Media.summary(id)
  end

  test "the shallowest page wins", %{id: id, out: out} do
    put(out, "a/index.html", 1)
    put(out, "a/b/index.html", 2)
    put(out, "a/b/c.png", 3)
    assert %{count: 1, cover: nil} = Media.summary(id)
  end

  test "any change moves the revision", %{id: id, out: out} do
    put(out, "x.png", 10)
    before = Media.summary(id).rev
    File.rename!(Path.join(out, "x.png"), Path.join(out, "y.png"))
    refute Media.summary(id).rev == before
  end
end
