defmodule Loom.Agent.Store do
  @moduledoc """
  On-disk persistence for agent sessions. Plain files, no database.

  The data is two append-only logs plus a small mutable header, written and read
  by one process per session. None of what a database gives you — indexes,
  cross-row queries, multi-writer concurrency — applies here, so the cost of
  SQLite (a NIF dependency, a schema to migrate) would buy nothing. JSONL also
  keeps the transcript greppable with `tail`/`jq`, which matters because it is
  the thing you read by hand when debugging an agent.

      ~/.loom/sessions/<id>/meta.json     header, rewritten in place
      ~/.loom/sessions/<id>/events.jsonl  normalized transcript events, append-only
      ~/.loom/sessions/<id>/files/…        what the user attached to the session
      ~/.loom/sessions/<id>/output/…       what the agent made for the user
      ~/.loom/sessions/.trash/<id>.<ms>/   a deleted session, kept whole

  Under the user's home rather than the release, because `priv/` is replaced
  wholesale by a deploy and none of this should be.

  ## Why there is no message log

  There used to be a second log holding the raw API messages, because loom ran
  the agent loop and needed something to resume from. The backends own the
  conversation now — Claude Code in `~/.claude/projects/…`, Codex in its thread
  store — so keeping a parallel copy here would be a second source of truth with
  nothing to reconcile it against.

  `events.jsonl` is therefore **display truth only**. It can legitimately differ
  from the backend's history: text streamed before an interrupt is in the
  transcript a user watched, but the backend discards it. Never try to correct
  one from the other.

  ## Durability

  Logs are opened with `:sync`, so each append reaches the disk before it
  returns. An agent turn takes seconds, so a few milliseconds of fsync per line
  is free — and it means the state on disk is never behind the state the model
  has already acted on.
  """

  require Logger

  @meta_file "meta.json"
  @events_file "events.jsonl"

  # ── Layout ────────────────────────────────────────────────────────────────

  @doc """
  Loom's own directory — `~/.loom`, or `LOOM_HOME` when it is set.

  Everything loom owns lives here: session headers, transcripts, and the files
  a user attached. Deliberately not under the release, where a deploy would
  replace it.
  """
  def home do
    Application.get_env(:loom, :home) || Path.expand("~/.loom")
  end

  @doc "Root directory for all session data."
  def data_dir do
    Application.get_env(:loom, Loom.Agent, [])[:data_dir] || Path.join(home(), "sessions")
  end

  @doc "Directory holding one session's header, logs, and session memory."
  def session_dir(id), do: Path.join(data_dir(), id)

  @doc """
  Directory holding the files a user attached to this session.

  Inside the session directory on purpose: deleting a session takes its
  attachments with it, and a path says on sight which conversation it belongs
  to. See `Loom.Agent.Files`.
  """
  def files_dir(id), do: Path.join(session_dir(id), "files")

  @doc """
  Directory the agent writes deliverables into for the user to download. The
  other direction from `files_dir/1`; see `Loom.Agent.Output`.
  """
  def output_dir(id), do: Path.join(session_dir(id), "output")

  @doc """
  Bring sessions written before the data directory moved to `~/.loom` along.

  Copies, never moves, and skips any session that already exists in the new
  location — so it is idempotent and cannot overwrite live state. Leaving the
  old copy behind costs a few megabytes and is the difference between a mistake
  here being annoying and being unrecoverable.

  Per session rather than "only if the target directory is absent": an upload
  or a new session creates that directory, and a boot after one of those must
  still find the old conversations.
  """
  def migrate_legacy do
    legacy = legacy_dir()

    copied =
      case File.ls(legacy) do
        {:ok, ids} -> Enum.count(ids, &copy_legacy(legacy, &1))
        {:error, _} -> 0
      end

    if copied > 0 do
      Logger.info("Loom.Agent.Store copied #{copied} session(s) from #{legacy} to #{data_dir()}")
    end

    :ok
  rescue
    error ->
      # A failed migration must not stop the node from booting: the old
      # directory is untouched, so the worst case is sessions not showing up
      # until someone looks at this line.
      Logger.error("Loom.Agent.Store could not migrate legacy sessions: #{inspect(error)}")
      :error
  end

  # Where sessions lived before `~/.loom`. Overridable so the migration can be
  # tested against a directory of its own rather than the release's real one.
  defp legacy_dir do
    Application.get_env(:loom, Loom.Agent, [])[:legacy_dir] ||
      Path.join(to_string(:code.priv_dir(:loom)), "agent_sessions")
  end

  defp copy_legacy(legacy, id) do
    from = Path.join(legacy, id)
    to = session_dir(id)

    # A directory with no header is not a session — the old location collected
    # a few stray temp directories from tests.
    if File.regular?(Path.join(from, @meta_file)) do
      # Entry by entry, never overwriting. A session that is already half in the
      # new location — a header rewritten there while its transcript stayed
      # behind — still gets the rest of itself back.
      missing = Enum.reject(File.ls!(from), &File.exists?(Path.join(to, &1)))

      if missing == [] do
        false
      else
        File.mkdir_p!(to)
        for entry <- missing, do: File.cp_r!(Path.join(from, entry), Path.join(to, entry))
        true
      end
    else
      false
    end
  end

  # ── Meta ──────────────────────────────────────────────────────────────────

  @doc """
  Write (or rewrite) a session's header.

  Written to a temp file and renamed, so a crash mid-write leaves the previous
  header intact rather than a truncated one. The append-only logs need no such
  care — a torn final line is simply dropped on read.
  """
  def write_meta(id, meta) do
    dir = session_dir(id)
    File.mkdir_p!(dir)
    path = Path.join(dir, @meta_file)
    tmp = path <> ".tmp"

    File.write!(tmp, Jason.encode_to_iodata!(meta))
    File.rename!(tmp, path)
    :ok
  end

  @doc """
  Read one session's header, or `:error` if it is missing, unreadable, or not
  a header we recognise.

  Never raises: `list_metas/0` walks whatever happens to be in the data
  directory, and one bad entry must not stop the rest of the sessions from
  coming back.
  """
  def read_meta(id) do
    with {:ok, body} <- File.read(Path.join(session_dir(id), @meta_file)),
         {:ok, raw} <- Jason.decode(body),
         %{"id" => _} <- raw do
      {:ok, Map.new(raw, fn {key, value} -> {atomize(key), value} end)}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @doc """
  Every session header on disk, oldest first.

  Deliberately cheap: reading only the headers is what lets startup bring every
  session's process up without touching the logs.
  """
  def list_metas do
    case File.ls(data_dir()) do
      {:ok, ids} ->
        ids
        |> Enum.sort()
        |> Enum.map(&read_meta/1)
        |> Enum.flat_map(fn
          {:ok, meta} -> [meta]
          :error -> []
        end)
        |> Enum.sort_by(& &1[:created_at])

      {:error, :enoent} ->
        []

      {:error, reason} ->
        Logger.warning("Loom.Agent.Store cannot list #{data_dir()}: #{inspect(reason)}")
        []
    end
  end

  @doc """
  Where deleted sessions go — `.trash` inside `data_dir/0`. The dot keeps it
  out of `list_metas/0` (no header) and out of anyone's `a_*` glob.
  """
  def trash_dir, do: Path.join(data_dir(), ".trash")

  @doc """
  Move a session's directory into `trash_dir/0`, as `<id>.<unix ms>` so the
  same id can be deleted twice. Nothing is ever removed: getting a session back
  is a `mv` away, and emptying the trash is left to a human.

  Refuses anything that is not a single plain path segment. `Path.join(dir, "")`
  is `dir`, so an empty id once took every session down with it.
  """
  def delete_session(id) do
    if valid_id?(id) do
      trash = trash_dir()
      File.mkdir_p!(trash)
      target = Path.join(trash, "#{id}.#{System.system_time(:millisecond)}")

      case File.rename(session_dir(id), target) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_id}
    end
  end

  defp valid_id?(id) do
    is_binary(id) and id != "" and not String.starts_with?(id, ".") and Path.basename(id) == id
  end

  # ── Append-only logs ──────────────────────────────────────────────────────

  @doc """
  Open a session's logs for appending.

  Returns a handle to pass to `append_event/2`. The owning session holds it for
  its lifetime and closes it in `terminate/2`; re-opening per write would cost
  two syscalls per line for no benefit.
  """
  def open_logs(id) do
    dir = session_dir(id)
    File.mkdir_p!(dir)

    with {:ok, events} <- open_append(Path.join(dir, @events_file)) do
      {:ok, %{events: events}}
    end
  end

  defp open_append(path), do: :file.open(path, [:append, :binary, :sync, :raw])

  @doc "Close a log handle. Safe to call with `nil`."
  def close_logs(nil), do: :ok

  def close_logs(%{events: events}) do
    :file.close(events)
    :ok
  end

  @doc "Append one transcript event."
  def append_event(%{events: io}, event), do: append_line(io, event)
  def append_event(nil, _event), do: :ok

  defp append_line(io, term) do
    case :file.write(io, [Jason.encode_to_iodata!(term), "\n"]) do
      :ok ->
        :ok

      {:error, reason} ->
        # Losing a line is survivable (see moduledoc) and must not take the
        # conversation down with it, so this is logged rather than raised.
        Logger.error("Loom.Agent.Store append failed: #{inspect(reason)}")
        :ok
    end
  end

  # ── Reading logs back ─────────────────────────────────────────────────────

  @doc """
  Read a session's transcript events, newest first, at most `limit` of them.

  Decoded back into the exact shape `emit/3` produces, so a restored event is
  indistinguishable from a fresh one — atom keys, and `kind`/`status` as atoms
  rather than the strings JSON gives back.

  The conversion is explicit rather than `Jason`'s `keys: :atoms!` because that
  would also rewrite nested data: a tool's `input` carries arbitrary
  model-supplied keys, which must stay strings and would otherwise raise the
  moment the model used a name no atom exists for.

  Read from the end backwards, so only the lines asked for are read and
  decoded: restoring a 37 MB transcript for its last 500 events took 314 ms
  when the whole file was decoded first.
  """
  def read_events(id, limit) do
    with_events(id, [], fn fd, size ->
      {lines, _more} = lines_before(fd, size, limit)
      lines |> decode_lines() |> Enum.reverse()
    end)
  end

  @doc """
  Up to `limit` events with a seq below `seq`, oldest first, and whether there
  are earlier ones still: a page of history above what a client holds.
  """
  def events_before(id, seq, limit) do
    with_events(id, {[], false}, fn fd, size ->
      {lines, more} = lines_before(fd, offset_of(fd, size, seq), limit)
      {decode_lines(lines), more}
    end)
  end

  @doc """
  Up to `limit` events from `seq` on, oldest first, and whether there are later
  ones: a page of history below a point, as a search hit jumps to.
  """
  def events_from(id, seq, limit) do
    with_events(id, {[], false}, fn fd, size ->
      {lines, more} = lines_from(fd, offset_of(fd, size, seq), size, limit)
      {decode_lines(lines), more}
    end)
  end

  defp with_events(id, empty, fun) do
    path = Path.join(session_dir(id), @events_file)

    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          {:ok, size} = :file.position(fd, :eof)
          fun.(fd, size)
        after
          :file.close(fd)
        end

      {:error, :enoent} ->
        empty

      {:error, reason} ->
        Logger.warning("Loom.Agent.Store cannot read #{path}: #{inspect(reason)}")
        empty
    end
  end

  defp decode_lines(lines) do
    Enum.flat_map(lines, fn line ->
      with {:ok, raw} <- Jason.decode(line), {:ok, event} <- decode_event(raw) do
        [event]
      else
        # A torn trailing line from a crash mid-append. Dropping it is the
        # whole reason an append-only log needs no recovery procedure.
        _ -> []
      end
    end)
  end

  # ── Finding a line by seq ─────────────────────────────────────────────────
  #
  # The log is one file, appended to in seq order, so a seq is found by
  # bisecting byte offsets: land anywhere, skip to the next line start, read
  # that line's seq, go left or right. About twenty short reads find any line
  # in a transcript of tens of thousands, so nothing (no index, no cached
  # offsets) is kept beside the file to go stale when it is rebuilt.

  @read 16_384

  # Where the first line with a seq of at least `seq` starts; `size` if none.
  defp offset_of(fd, size, seq), do: bisect(fd, 0, size, seq)

  # `lo` is a line start with only smaller seqs before it; the answer is in
  # `lo..hi`. Close in, the rest is read straight through.
  defp bisect(fd, lo, hi, seq) when hi - lo <= 4 * @read, do: scan(fd, lo, hi, seq)

  defp bisect(fd, lo, hi, seq) do
    case probe(fd, skip_line(fd, div(lo + hi, 2)), hi) do
      {_start, next, line_seq} when line_seq < seq -> bisect(fd, next, hi, seq)
      {start, _next, _line_seq} -> bisect(fd, lo, start, seq)
      nil -> scan(fd, lo, hi, seq)
    end
  end

  defp scan(fd, pos, hi, seq) do
    case probe(fd, pos, hi) do
      {_start, next, line_seq} when line_seq < seq -> scan(fd, next, hi, seq)
      {start, _next, _line_seq} -> start
      nil -> hi
    end
  end

  # The first whole line at or after `pos` and before `hi` that has a seq:
  # where it starts, where the next begins, and its seq.
  defp probe(fd, pos, hi) when pos < hi do
    case read_line(fd, pos) do
      {line, next} ->
        case Jason.decode(line) do
          {:ok, %{"seq" => seq}} when is_integer(seq) -> {pos, next, seq}
          _ -> probe(fd, next, hi)
        end

      nil ->
        nil
    end
  end

  defp probe(_fd, _pos, _hi), do: nil

  # The start of the first line beginning after `pos`.
  defp skip_line(_fd, 0), do: 0

  defp skip_line(fd, pos) do
    case read_line(fd, pos - 1) do
      {_rest, next} -> next
      nil -> pos
    end
  end

  # The line starting at `pos`, without its newline, and where the next one
  # starts; nil at the end or for a last line not yet finished.
  defp read_line(fd, pos), do: read_line(fd, pos, pos, [])

  defp read_line(fd, start, at, acc) do
    case :file.pread(fd, at, @read) do
      {:ok, chunk} ->
        case :binary.match(chunk, "\n") do
          {i, 1} ->
            line = IO.iodata_to_binary(Enum.reverse([binary_part(chunk, 0, i) | acc]))
            {line, at + i + 1}

          :nomatch ->
            read_line(fd, start, at + byte_size(chunk), [chunk | acc])
        end

      _eof ->
        nil
    end
  end

  # Up to `n` whole lines ending at `pos` (a line start), oldest first, and
  # whether any come before them. Read backwards a chunk at a time.
  defp lines_before(fd, pos, n), do: back(fd, pos, n, "", 0)

  defp back(fd, pos, n, acc, newlines) when pos > 0 and newlines <= n do
    from = max(pos - 4 * @read, 0)
    {:ok, chunk} = :file.pread(fd, from, pos - from)
    back(fd, from, n, chunk <> acc, newlines + length(:binary.matches(chunk, "\n")))
  end

  defp back(_fd, pos, n, acc, _newlines) do
    parts = :binary.split(acc, "\n", [:global])
    # Before the first newline is the tail of a line that began earlier, unless
    # the start of the file was reached; after the last, a line still being
    # written (or nothing).
    parts = if pos > 0, do: tl(parts), else: parts
    lines = parts |> Enum.drop(-1) |> Enum.reject(&(&1 == ""))
    {Enum.take(lines, -n), pos > 0 or length(lines) > n}
  end

  # Up to `n` whole lines from `pos` on, and whether more follow.
  defp lines_from(fd, pos, size, n), do: forward(fd, pos, size, n, [])

  defp forward(_fd, pos, size, 0, acc), do: {Enum.reverse(acc), pos < size}

  defp forward(fd, pos, size, n, acc) do
    case read_line(fd, pos) do
      {"", next} -> forward(fd, next, size, n, acc)
      {line, next} -> forward(fd, next, size, n - 1, [line | acc])
      nil -> {Enum.reverse(acc), false}
    end
  end

  defp decode_event(%{"seq" => seq, "at" => at, "kind" => kind, "payload" => payload})
       when is_integer(seq) and is_binary(kind) and is_map(payload) do
    {:ok, %{seq: seq, at: at, kind: atomize(kind), payload: decode_payload(payload)}}
  end

  defp decode_event(_), do: :error

  # Only the top-level payload keys become atoms. `input` and `details` hold
  # opaque nested data (tool arguments, error bodies) and are left untouched.
  defp decode_payload(payload) do
    Map.new(payload, fn {key, value} -> {atomize(key), decode_value(key, value)} end)
  end

  defp decode_value(key, value) when key in ["status", "reason"] and is_binary(value),
    do: atomize(value)

  defp decode_value(_key, value), do: value

  # Falls back to the string when no such atom exists, so one unfamiliar field
  # degrades that field instead of discarding an otherwise good event — and a
  # corrupt file can never grow the atom table.
  defp atomize(string) do
    String.to_existing_atom(string)
  rescue
    ArgumentError -> string
  end
end
