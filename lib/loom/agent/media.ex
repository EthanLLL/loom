defmodule Loom.Agent.Media do
  @moduledoc """
  A session's files as one album, for its card on the canvas: how many there
  are, the newest picture to show on it, and a revision that changes whenever
  any of them does. In every summary, as `media`, so a client knows which
  sessions to list again (`GET /api/agents/:id/tree`) without asking them all.

  Uploads (`files/`) and outputs (`output/`) count alike. A directory under
  `output/` with an `index.html` is one item, the page, however many files it
  holds; the shallowest such directory wins. `output/index.html` itself is a
  file like any other.

  Made from the output snapshot the session already keeps, and one listing of
  `files/`, so a summary costs no walk of its own.
  """

  alias Loom.Agent.{Files, Output}

  @pictures ~w(png jpg jpeg gif webp heic avif bmp)
  @videos ~w(mp4 mov m4v webm)

  @doc """
  `%{count:, cover:, rev:}`: `cover` is `%{section:, path:, mtime:}` for the
  newest picture or video (an attachment's `path` is its stored name), or nil.
  """
  def summary(session_id, outputs \\ nil) do
    outputs = outputs || Output.snapshot(session_id)
    files = Files.list(session_id)

    items =
      Enum.map(files, &{"files", &1.path, &1.mtime}) ++ items(outputs)

    cover =
      items
      |> Enum.filter(fn {_section, path, _mtime} -> visual?(path) end)
      |> Enum.max_by(fn {_section, _path, mtime} -> mtime end, fn -> nil end)

    %{
      count: length(items),
      cover: cover && %{section: elem(cover, 0), path: elem(cover, 1), mtime: elem(cover, 2)},
      rev:
        :erlang.phash2(
          {Enum.map(files, &{&1.path, &1.size, &1.mtime}), Enum.sort(Map.to_list(outputs))}
        )
    }
  end

  # Output files, each page directory folded into one item (its path, its
  # newest mtime).
  defp items(outputs) do
    pages =
      for {path, _} <- outputs,
          Path.basename(path) == "index.html",
          Path.dirname(path) != ".",
          into: MapSet.new(),
          do: Path.dirname(path)

    outputs
    |> Enum.group_by(fn {path, _} -> page(path, pages) || path end, fn {_, {_size, mtime}} ->
      mtime
    end)
    |> Enum.map(fn {path, mtimes} -> {"output", path, Enum.max(mtimes)} end)
  end

  defp page(path, pages) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.find(&MapSet.member?(pages, &1))
  end

  defp visual?(path) do
    ext = path |> Path.extname() |> String.trim_leading(".") |> String.downcase()
    ext in @pictures or ext in @videos
  end
end
