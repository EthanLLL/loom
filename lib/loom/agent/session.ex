defmodule Loom.Agent.Session do
  @moduledoc """
  One conversation: one GenServer bound for life to one Claude Code session or
  one Codex thread.

  Loom no longer runs an agent loop. This process owns everything the backend
  does not: event numbering, the replayable transcript, the title, and status.
  The agent loop, the tools, the context window and the system prompt all
  belong to the backend now — see `docs/backends.md`.

  ## Status is what the backend said

  Three statuses: `:idle`, `:starting` (a prompt handed to the backend, which
  has not said the turn started) and `:running` (it has, and has not said it
  ended). Only a user's message starts a turn: handed over, `:idle` becomes
  `:starting`. Everything after is the backend's word — `{:started, _}` and
  `{:ended, reason, _}` from `Loom.Agent.Backend.decode/2` — and an end with no
  turn running is only logged. The session never declares a turn over itself,
  and keeps no messages back.

  ## A message typed mid-turn joins that turn

  Every backend injects a mid-turn message into the running turn — Claude Code
  at the next tool-result boundary, Codex immediately via `turn/steer` (both
  measured; see `Loom.Agent.Backend`). So a message that arrives while the agent
  is working is handed straight over: the point of typing "no, not like that" is
  that it lands before the work is finished.

  A message the backend refuses, to start a turn or to join one, is marked
  undelivered (an `:undelivered` event naming its seq) and is not retried,
  queued or merged with the next one.

  ## Stopping is a request

  `interrupt/1` passes the stop to the backend and changes nothing here. The
  backend's contract is to end the turn `:interrupted`, and that end is what
  moves the session to `:idle`.

  ## The backend is kept warm, then let go

  Claude Code holds a ~275 MB process, Kiro ~500 MB, Antigravity ~280 MB, so that later turns skip a
  cold start of about 4 s. That is worth paying while someone is working and
  pure waste once they walk away, so a timer releases it after
  `LOOM_IDLE_RELEASE_MINUTES` (default 5) with no turn. The conversation is
  unaffected — it lives in the backend's own store — the next turn just pays
  the cold start again. For Codex this is a no-op.

  `/reload` (`Loom.Agent.reload_backends/0`) lets every session's backend go at
  once instead of on the timer, so changed config is read on the next turn. A
  session that is mid-turn sets `reload_after_turn` and lets go when it ends.

  ## A restart mid-turn ends the turn, not resumes it

  The old loop could pick a turn back up after a crash because it owned the loop.
  A backend turn is a child process of this node, so it dies with the node and
  cannot be rejoined. Re-submitting is worse than it looks: the user's message is
  already in the backend's own history, so the model would see it twice.

  So a session found mid-turn on disk ends that turn as it comes back, with a
  `:turn_done` of reason `:restarted`, and is `:idle`. A clean stop and a crash
  take the same path: the header keeps the status it had either way.

  ## Fan-out to several devices

  Unchanged, and still the reason this process exists at all: every state change
  becomes an event with a monotonic `seq`, appended to `events.jsonl` and
  broadcast on `"agent:<id>"`. Clients join with the last `seq` they saw and get
  only what they missed. Transient deltas go out on the same topic as
  `{:agent_delta, id, delta}` and are never persisted — a client that missed one
  gets the authoritative event instead.

  Deltas carry their own monotonic `delta_seq` for the same reason events carry
  `seq`: so a client can tell a delta it has already applied from a new one.
  Text deltas are *appended*, so applying one twice visibly corrupts the output
  — and double delivery really happens. phoenix.js skips the leave push when a
  channel has not finished joining (it fakes a local "ok" instead), so a client
  that mounts and immediately remounts — React StrictMode does exactly this —
  leaves a channel process alive on the server, subscribed and pushing. Events
  survived it because `seq` deduplicated them; deltas interleaved the same text
  with itself.
  """
  use GenServer, restart: :transient

  require Logger

  alias Loom.Agent.Backend
  alias Loom.Agent.Files
  alias Loom.Agent.Instructions
  alias Loom.Agent.Media
  alias Loom.Agent.Output
  alias Loom.Agent.Store

  # How many events stay in memory for replay. A client that has been away
  # longer gets `truncated_before` and reloads.
  @transcript_limit 500

  @title_limit 80

  # How long a finished session keeps its backend warm, unless configured
  # (`LOOM_IDLE_RELEASE_MINUTES`): enough for a quick follow-up. Past it a turn
  # pays a ~4 s cold start, cheap beside a warm process's memory.
  @idle_release_ms :timer.minutes(5)

  # What counts as the session being used, for `last_active_at`. Not `:status`,
  # nor the end a restart gives a turn it cut short: a restart restores every
  # session, and must not make them all "just now". See `activity?/1`.
  @activity [:user, :assistant_text, :turn_done]

  # A turn is under way: handed to the backend, and not yet ended by it.
  @busy [:starting, :running]

  # ── Public API ──────────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: via(Keyword.fetch!(opts, :id)))
  end

  @doc """
  Submit a user message.

  Always recorded. Returns `{:ok, :started}` if it began a turn, `{:ok,
  :steered}` if it was handed to the one running, and `{:ok, :undelivered}` if
  the backend refused it, which the transcript says as well.

  `opts` accepts `:origin` (which device sent it), `:client_msg_id` (so the
  sender can reconcile its optimistic bubble with the broadcast one) and
  `:files` — paths of this session's uploaded attachments, which are appended to
  the message the backend sees but kept out of the one that is displayed.
  """
  def submit(id, text, opts \\ []), do: GenServer.call(via(id), {:submit, text, opts})

  @doc """
  Ask the backend to stop the running turn, like pressing escape. `:ok` once
  it has the request, or `{:error, reason}` if it refused. Either way the
  status is unchanged until the backend ends the turn. See the moduledoc.
  """
  def interrupt(id), do: GenServer.call(via(id), :interrupt)

  @doc """
  Rename the session.

  Local to loom: the title is a sidebar label, not conversation state, so it is
  never pushed to the backend. That also avoids inventing an answer to "who wins
  when the backend renames it too".
  """
  def rename(id, title), do: GenServer.call(via(id), {:rename, title})

  @doc """
  Put the session in a directory of the session list (`""` is the root). A
  label like the title: only the header changes. See `Loom.Agent.Directory`.
  """
  def move(id, directory), do: GenServer.call(via(id), {:move, directory})

  @doc """
  Switch the model, one of the backend's `models/1`. From the next turn on: one
  in flight finishes on the model it started with. Said in the transcript, so a
  change of voice halfway down a conversation has its explanation right there.
  """
  def set_model(id, model), do: GenServer.call(via(id), {:set_model, model})

  @doc """
  The user has seen the conversation up to `seq`: a device has it open and in
  front of them. A turn that ended after the last such `seq` leaves the session
  unread (`unread` in its summary) until one comes in that covers it.

  Said by the page with the conversation on screen, not by anything that only
  submits: a turn asked for on a phone call is still waiting to be read.
  """
  def seen(id, seq), do: GenServer.cast(via(id), {:seen, seq})

  @doc """
  The session's files changed outside a turn (an upload, a rename, a delete):
  its summary's `media` is made again. See `Loom.Agent.Media`.
  """
  def files_changed(id), do: GenServer.cast(via(id), :files_changed)

  @doc """
  Attach for replay. Returns the session's metadata plus every event after
  `since_seq` (pass 0 for the whole retained transcript).
  """
  def attach(id, since_seq \\ 0), do: GenServer.call(via(id), {:attach, since_seq})

  @doc """
  Delete the session: answered at once, the slow part after.

  The header is marked `:deleting` and the session leaves every device's list
  before the reply; then the process stops, takes its backend down (killing a
  CLI's process tree waits for it to die) and moves its directory to the trash
  as it exits. It is the only writer of its directory, so nothing can recreate
  the directory after the move, and anything sent meanwhile is never handled.
  A restart that finds the mark finishes the move instead of restoring.
  """
  def delete(id), do: GenServer.call(via(id), :delete)

  @doc """
  Session metadata without the transcript: the header this session last
  announced to the lobby, read from the registry, so it never waits on the
  process (which may be busy in a backend call). nil when there is no such
  session, or it has not finished starting.
  """
  def info(id) do
    case Registry.lookup(Loom.Agent.Registry, id) do
      [{_pid, %{} = meta}] -> meta
      _ -> nil
    end
  end

  @doc "`info/1` of every live session, in no order. See `Loom.Agent.list_sessions/0`."
  def list do
    Registry.select(Loom.Agent.Registry, [{{:_, :_, :"$1"}, [{:is_map, :"$1"}], [:"$1"]}])
  end

  def topic(id), do: "agent:#{id}"
  def via(id), do: {:via, Registry, {Loom.Agent.Registry, id}}

  # ── GenServer ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    # Trap exits so `terminate/2` runs on a supervisor shutdown — that is where
    # the backend is torn down. Without it a stopped session leaves a `claude`
    # process running, or a codex thread holding its writer lock.
    Process.flag(:trap_exit, true)

    id = Keyword.fetch!(opts, :id)

    # State on disk always wins over whatever the caller asked for. Two paths
    # land here and both must reattach rather than start over: the explicit
    # restore at boot, and the supervisor restarting us with the *original* spec
    # after a crash. Treating the second as new would bind a second backend
    # conversation to a session that already has one.
    case Store.read_meta(id) do
      {:ok, %{status: "deleting"}} ->
        # Stopped between the mark and the move: finish the delete.
        Store.delete_session(id)
        {:stop, :deleted}

      {:ok, meta} ->
        restore(id, meta)

      :error ->
        if Keyword.get(opts, :restore, false) do
          {:stop, {:no_such_session, id}}
        else
          start_fresh(id, opts)
        end
    end
  end

  defp start_fresh(id, opts) do
    with {:ok, backend} <- requested_backend(opts),
         {:ok, logs} <- Store.open_logs(id) do
      now = System.system_time(:millisecond)

      state = %{
        blank_state(id)
        | backend: backend,
          title: Keyword.get(opts, :title),
          created_at: now,
          last_active_at: now,
          logs: logs,
          outputs: outputs(id)
      }

      state = %{state | media: Media.summary(id, state.outputs)}

      case Backend.impl(backend).start(id, backend_meta(id, backend, opts)) do
        {:ok, handle} ->
          state = %{state | handle: handle}
          persist_meta(state)
          {:ok, state}

        {:error, reason} ->
          Store.close_logs(logs)
          {:stop, {:backend_failed, reason}}
      end
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # No default on purpose. The binding is permanent — the conversation lives in
  # the backend's own store, so there is nothing to migrate — and guessing would
  # silently commit the user to the wrong engine.
  defp requested_backend(opts) do
    case Backend.parse(Keyword.get(opts, :backend)) do
      {:ok, backend} -> {:ok, backend}
      :error -> {:error, {:backend_required, Keyword.get(opts, :backend)}}
    end
  end

  # `:cwd` is only ever a test or operator override. A session has no project
  # root; the backend falls back to `:workspace` (or the user's home).
  defp backend_meta(id, backend, opts) do
    %{
      cc_cwd: Keyword.get(opts, :cwd),
      codex_cwd: Keyword.get(opts, :cwd),
      cc_profile: Keyword.get(opts, :profile),
      codex_profile: Keyword.get(opts, :profile),
      kiro_cwd: Keyword.get(opts, :cwd),
      agy_cwd: Keyword.get(opts, :cwd),
      instructions: Instructions.for_session(id, backend),
      # A new session starts on the first model its backend lists, named, so
      # what it runs is what the picker shows. nil only if the engine listed
      # none: then the engine picks.
      model: first_model(backend, Keyword.get(opts, :profile))
    }
  end

  defp first_model(backend, profile) do
    case Loom.Agent.Models.get(backend, profile) do
      [%{id: id} | _] -> id
      [] -> nil
    end
  end

  # The directory as the session starts. Made first, so the agent can write
  # straight into it; snapshotted so that only what a turn produces is
  # announced — a restart must not re-offer every file made last week.
  defp outputs(id) do
    Output.ensure_dir(id)
    Output.snapshot(id)
  end

  defp restore(id, meta) do
    with {:ok, backend} <- recorded_backend(meta),
         {:ok, logs} <- Store.open_logs(id),
         {:ok, handle} <-
           reattach(
             backend,
             id,
             Map.put(meta, :instructions, Instructions.for_session(id, backend)),
             logs
           ) do
      transcript = Store.read_events(id, @transcript_limit)

      state = %{
        blank_state(id)
        | backend: backend,
          handle: handle,
          title: meta[:title],
          directory: restore_directory(meta[:directory]),
          created_at: meta[:created_at],
          last_active_at: last_active(transcript) || meta[:created_at],
          transcript: transcript,
          # A full window may have more on disk before it; a client asks for
          # those pages itself (`Store.events_before/3`).
          truncated_before:
            if(length(transcript) >= @transcript_limit, do: List.last(transcript).seq - 1),
          # After an unclean stop (SIGKILL) the header's seq can trail the
          # events already on disk; resuming from it would reissue seqs the
          # browser has seen, and it drops them as duplicates.
          seq: max(meta[:seq] || 0, last_seq(transcript)),
          usage: meta[:usage],
          context_tokens: meta[:context_tokens] || 0,
          context_window: meta[:context_window],
          turns: meta[:turns] || 0,
          seen_seq: meta[:seen_seq] || 0,
          ended_seq: meta[:ended_seq] || 0,
          logs: logs,
          outputs: outputs(id)
      }

      state = %{state | media: Media.summary(id, state.outputs)}

      if meta[:status] in ["running", "starting"] do
        # It was mid-turn when the node stopped. The turn went with it and
        # cannot be rejoined; re-sending would repeat a message the backend
        # has already recorded. See the moduledoc.
        #
        # Ending it writes to disk, which can fail (a full disk). The session
        # comes up idle regardless: failing `init` here would fail every
        # restart of it in a row and use up the supervisor's for all sessions.
        try do
          {:ok, end_turn(%{state | status: :running}, :restarted, %{})}
        rescue
          error ->
            Logger.error(
              "Session #{id}: cannot record the turn the restart ended: " <>
                Exception.message(error)
            )

            state = %{state | status: :idle}
            announce(state)
            {:ok, state}
        end
      else
        announce(state)
        {:ok, state}
      end
    else
      {:error, reason} -> {:stop, {:restore_failed, reason}}
    end
  end

  defp last_seq([]), do: 0
  defp last_seq(transcript), do: transcript |> Enum.map(& &1.seq) |> Enum.max()

  # A header with no usable `backend` cannot be reattached to anything. Refusing
  # with a reason beats guessing an engine and opening an empty conversation
  # under the old title — and beats crashing, which is what an unmatched `:error`
  # in the `with` above used to do.
  defp recorded_backend(meta) do
    case Backend.parse(Backend.meta_get(meta, :backend)) do
      {:ok, backend} -> {:ok, backend}
      :error -> {:error, {:no_backend_recorded, meta[:backend]}}
    end
  end

  defp reattach(backend, id, meta, logs) do
    case Backend.impl(backend).resume(id, meta) do
      {:ok, handle} ->
        {:ok, handle}

      {:error, reason} ->
        Store.close_logs(logs)
        {:error, reason}
    end
  end

  # A header written before directories existed, or edited by hand into
  # something that is not a path, is at the root.
  defp restore_directory(directory) do
    case Loom.Agent.Directory.normalize(directory) do
      {:ok, directory} -> directory
      {:error, _} -> ""
    end
  end

  defp blank_state(id) do
    %{
      id: id,
      backend: nil,
      # Backend-private. Only `Backend.persist/1` knows what of it to keep.
      handle: nil,
      title: nil,
      # Where the session list files it; `""` is the root.
      directory: "",
      created_at: nil,
      # When the last message went either way; orders the sidebar. Derived from
      # the transcript on restore rather than stored.
      last_active_at: nil,
      status: :idle,
      # Normalized events for clients, newest first.
      transcript: [],
      seq: 0,
      # Deltas are not persisted, so this restarts at 0 on every restore — which
      # is fine: a client that reattaches also discards its streaming buffers.
      delta_seq: 0,
      truncated_before: nil,
      logs: nil,
      # Straight from the backend's own report. No token counting here any more.
      usage: nil,
      context_tokens: 0,
      # The model's context window, as the backend reports it. Codex sends it
      # outright; Claude Code carries it on `modelUsage`.
      context_window: nil,
      turns: 0,
      # Unread is a turn that ended after what the user has seen: the seq of
      # the last turn's end, and the newest seq a device has had on screen.
      seen_seq: 0,
      ended_seq: 0,
      # Timer that releases the warm backend process once nothing is happening.
      release_timer: nil,
      # `/reload` arrived mid-turn: let the backend go as soon as the turn ends.
      reload_after_turn: false,
      # The output directory as of the last turn's end. See `Loom.Agent.Output`.
      outputs: %{},
      # The files as one album, in the summary. See `Loom.Agent.Media`.
      media: nil
    }
  end

  # ── Calls ───────────────────────────────────────────────────────────────

  @impl true
  def handle_call({:submit, text, opts}, _from, state) do
    text = to_string(text)

    # The client sends back paths that `Files.store/2` handed it. Checking them
    # against this session's own directory is the one validation that matters:
    # the model reads whatever path we name. See `Loom.Agent.Files`.
    case Files.verify(state.id, Keyword.get(opts, :files, [])) do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      {:ok, files} ->
        # An attachment on its own is a message. Dragging in a screenshot and
        # pressing send, with nothing typed, is a normal way to ask about it.
        cond do
          String.trim(text) == "" and files == [] -> {:reply, {:error, :empty}, state}
          reload?(text) and files == [] -> reload(state, text, opts)
          command?(text, "/cron") and files == [] -> list_cron(state, text, opts)
          true -> accept(state, text, files, opts)
        end
    end
  end

  def handle_call(:interrupt, _from, %{status: :idle} = state), do: {:reply, :ok, state}

  # Passed on, and nothing more: the turn is over when the backend says so.
  def handle_call(:interrupt, _from, state) do
    case Backend.impl(state.backend).interrupt(state.handle) do
      {:ok, handle} -> {:reply, :ok, %{state | handle: handle}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:rename, title}, _from, state) do
    title = title |> to_string() |> String.trim() |> String.slice(0, @title_limit)

    if title == "" do
      {:reply, {:error, :empty}, state}
    else
      state = emit(%{state | title: title}, :renamed, %{title: title})
      persist_meta(state)
      {:reply, :ok, state}
    end
  end

  # No transcript event, unlike a rename: where the session is filed says
  # nothing about the conversation. The header broadcast is what moves it.
  def handle_call({:move, directory}, _from, state) do
    case Loom.Agent.Directory.normalize(directory) do
      {:ok, directory} ->
        state = %{state | directory: directory}
        persist_meta(state)
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:set_model, model}, _from, state) do
    impl = Backend.impl(state.backend)

    case Enum.find(Loom.Agent.Models.get(state.backend, profile(state.handle)), &(&1.id == model)) do
      nil ->
        {:reply, {:error, "unknown model #{inspect(model)}"}, state}

      %{label: label} ->
        {:ok, handle} = impl.set_model(state.handle, model)
        state = emit(%{state | handle: handle}, :model_changed, %{model: model, label: label})
        persist_meta(state)
        {:reply, :ok, state}
    end
  end

  def handle_call({:attach, since_seq}, _from, state) do
    events =
      state.transcript
      |> Enum.take_while(&(&1.seq > since_seq))
      |> Enum.reverse()

    {:reply,
     {:ok,
      %{
        meta: meta(state),
        events: events,
        last_seq: state.seq,
        truncated_before: state.truncated_before
      }}, state}
  end

  def handle_call(:delete, _from, state) do
    state = %{state | status: :deleting}
    write_meta(state)
    index(meta(state))
    Phoenix.PubSub.broadcast(Loom.PubSub, Loom.Agent.lobby_topic(), {:agent_removed, state.id})
    {:stop, :normal, :ok, state}
  end

  # The header is written only when this reads a turn's end, so a page sending
  # one per event as a reply streams in costs a comparison. The newer seqs
  # still reach the disk with the next header write.
  @impl true
  def handle_cast({:seen, seq}, state) when is_integer(seq) do
    seq = min(seq, state.seq)

    cond do
      seq <= state.seen_seq ->
        {:noreply, state}

      unread?(state) and seq >= state.ended_seq ->
        state = %{state | seen_seq: seq}
        persist_meta(state)
        {:noreply, state}

      true ->
        {:noreply, %{state | seen_seq: seq}}
    end
  end

  def handle_cast({:seen, _seq}, state), do: {:noreply, state}

  # Files added, renamed or deleted from outside a turn: the album again, and
  # the summary if it moved. The turn's own snapshot (`outputs`) stays as it
  # was, so what a turn under way makes is still announced at its end.
  def handle_cast(:files_changed, state) do
    media = Media.summary(state.id)

    if media == state.media do
      {:noreply, state}
    else
      state = %{state | media: media}
      announce(state)
      {:noreply, state}
    end
  end

  # ── Backend output ──────────────────────────────────────────────────────

  @impl true
  def handle_info(:release_backend, %{status: status} = state) when status in @busy do
    # A turn started between the timer firing and this landing. Leave it alone
    # and try again when that turn ends.
    {:noreply, %{state | release_timer: nil}}
  end

  # Idle long enough to let the CLI go, so idle long enough to compact the heap
  # too: a long turn leaves garbage that would otherwise sit until the next.
  def handle_info(:release_backend, state) do
    {:noreply, release_backend(state), :hibernate}
  end

  def handle_info(:reload_backend, %{status: status} = state) when status in @busy do
    {:noreply, %{state | reload_after_turn: true}}
  end

  def handle_info(:reload_backend, state) do
    {:noreply, release_backend(state)}
  end

  def handle_info({:EXIT, _from, _reason}, state), do: {:noreply, state}

  def handle_info(message, state) do
    case Backend.impl(state.backend).decode(state.handle, message) do
      {:ok, handle, out} ->
        {:noreply, consume(%{state | handle: handle}, out)}

      :ignore ->
        Logger.debug("Loom.Agent.Session #{state.id} ignoring #{inspect(message)}")
        {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, %{status: :deleting} = state) do
    if state.handle, do: Backend.impl(state.backend).stop(state.handle)
    Store.close_logs(state.logs)
    Store.delete_session(state.id)
    :ok
  catch
    _, _ -> :ok
  end

  def terminate(_reason, state) do
    # Take the backend down with us: a `claude` process left running would keep
    # editing files for a conversation nobody is watching, and a codex thread
    # left claimed cannot be reopened. The status is written as it is, so a
    # turn this cuts short is ended on restore, as after a crash.
    if state.handle, do: Backend.impl(state.backend).stop(state.handle)

    write_meta(state)
    Store.close_logs(state.logs)
    :ok
  catch
    _, _ -> :ok
  end

  # ── The turn ────────────────────────────────────────────────────────────

  # Loom's own command, never sent to a backend. Only the whole message counts,
  # so a sentence that mentions /reload is still a sentence.
  defp reload?(text), do: command?(text, "/reload")

  defp command?(text, command), do: String.trim(text) == command

  # Shown like any message (the client is waiting for its `:user` event to
  # replace the optimistic bubble), then answered by loom itself. The backend
  # never sees it, so the turn state is untouched.
  defp reload(state, text, opts) do
    Loom.Agent.reload_backends()
    state = state |> echo(text, opts) |> emit(:reload_requested, %{})
    {:reply, {:ok, :reloaded}, state}
  end

  # `/cron` lists every scheduled job, in whichever session it is typed. Jobs
  # are made by an agent over `bin/loom rpc`; see `Loom.Cron`.
  defp list_cron(state, text, opts) do
    jobs =
      try do
        Loom.Cron.list()
      catch
        :exit, _ -> []
      end

    state = state |> echo(text, opts) |> emit(:cron_jobs, %{jobs: jobs})
    {:reply, {:ok, :listed}, state}
  end

  defp echo(state, text, opts) do
    emit(state, :user, %{
      text: text,
      files: [],
      origin: Keyword.get(opts, :origin, "unknown"),
      client_msg_id: Keyword.get(opts, :client_msg_id),
      status: :sent
    })
  end

  # A submitted message, once its attachments have been vouched for.
  defp accept(state, text, files, opts) do
    state =
      state
      |> maybe_title(if String.trim(text) == "", do: Files.title(files), else: text)
      |> emit(:user, %{
        text: text,
        # Structured rather than folded into `text`, so a bubble can show
        # `shot.png` as a chip instead of an absolute path.
        files: files,
        origin: Keyword.get(opts, :origin, "unknown"),
        client_msg_id: Keyword.get(opts, :client_msg_id),
        status: :sent
      })

    # What the backend receives differs from what is displayed: it needs the
    # paths, the user does not want to read them.
    deliver(state, Files.prompt(text, files))
  end

  # Handed over once: mid-turn it joins the turn, otherwise it starts one. A
  # refusal marks it undelivered, by the seq of its `:user` event (the one just
  # emitted), and nothing tries again. The ref lets a backend that refuses a
  # steer only later name it.
  defp deliver(%{status: status, seq: seq} = state, message) when status in @busy do
    case Backend.impl(state.backend).steer(state.handle, message, seq) do
      {:ok, handle} -> {:reply, {:ok, :steered}, %{state | handle: handle}}
      {:error, reason} -> {:reply, {:ok, :undelivered}, undelivered(state, seq, reason)}
    end
  end

  defp deliver(%{seq: seq} = state, message) do
    case Backend.impl(state.backend).run_turn(state.handle, message) do
      {:ok, handle} ->
        # `:starting` rather than `:running`: Claude Code takes seconds to boot
        # before it says anything, and a UI with no state for that gap looks
        # hung. The backend's `{:started, _}` moves us to `:running`.
        state = %{state | handle: handle} |> cancel_release() |> set_status(:starting)
        {:reply, {:ok, :started}, state}

      {:error, reason} ->
        state =
          state
          |> emit(:error, %{message: "could not start the turn: #{inspect(reason)}"})
          |> undelivered(seq, reason)

        {:reply, {:ok, :undelivered}, state}
    end
  end

  defp undelivered(state, seq, reason) do
    message = if is_binary(reason), do: reason, else: inspect(reason)
    emit(state, :undelivered, %{seq: seq, message: message})
  end

  defp consume(state, out), do: Enum.reduce(out, state, &apply_out(&2, &1))

  defp apply_out(state, {:delta, delta}) do
    # Not persisted — deltas are a typewriter effect and the authoritative event
    # follows under the same `block_id`. But numbered, so a client can drop one
    # it has already applied; see the moduledoc.
    delta_seq = state.delta_seq + 1
    delta = Map.put(delta, :delta_seq, delta_seq)

    Phoenix.PubSub.broadcast(Loom.PubSub, topic(state.id), {:agent_delta, state.id, delta})
    %{state | delta_seq: delta_seq}
  end

  # From `:idle` too: Claude Code runs a turn of its own for a message that
  # outlived a stop, and that is shown as it happens.
  defp apply_out(state, {:started, _payload}) do
    state |> cancel_release() |> set_status(:running)
  end

  defp apply_out(%{status: status} = state, {:ended, reason, payload}) when status in @busy do
    end_turn(state, reason, payload)
  end

  # Nothing to end: a backend process exiting between turns, say.
  defp apply_out(state, {:ended, reason, payload}) do
    Logger.info(
      "Loom.Agent.Session #{state.id}: turn end (#{reason}) with no turn running: " <>
        inspect(payload, limit: 5)
    )

    state
  end

  defp apply_out(state, {:undelivered, seq, message}) do
    emit(state, :undelivered, %{seq: seq, message: message})
  end

  # Only the session says what its status is.
  defp apply_out(state, {:event, :status, _payload}), do: state

  defp apply_out(state, {:event, kind, payload}), do: emit(state, kind, payload)

  # The only way back to `:idle`, however the turn ended: `:completed`,
  # `:failed` or `:interrupted` by the backend, `:restarted` by a restore.
  defp end_turn(state, reason, payload) do
    done =
      payload
      |> Map.take([:stop_reason, :context_tokens, :context_window])
      |> Map.put(:reason, reason)

    state =
      state
      |> record_usage(payload)
      # Whatever the turn wrote is the user's, finished or not.
      |> collect_outputs()
      |> report_failure(reason, payload)
      |> emit(:turn_done, done)

    state = set_status(%{state | turns: state.turns + 1}, :idle)
    # A stop is the user's own doing, and a restart's is said on the page.
    state = if reason in [:completed, :failed], do: announce_turn_end(state), else: state
    schedule_release(state)
  end

  defp report_failure(state, :failed, %{reason: reason}) when is_binary(reason),
    do: emit(state, :error, %{message: reason})

  defp report_failure(state, :failed, payload),
    do: emit(state, :error, %{message: inspect(payload)})

  defp report_failure(state, _reason, _payload), do: state

  # For notifications (`Loom.Push`). The reply is the turn's last text, found by
  # reading back to the message that started it; an error after it wins, since
  # that is how the turn actually ended.
  defp announce_turn_end(state) do
    outcome =
      Enum.find_value(state.transcript, {:ok, nil}, fn
        %{kind: :error, payload: %{message: message}} -> {:error, message}
        %{kind: :assistant_text, payload: %{text: text}} -> {:ok, text}
        %{kind: :user} -> {:ok, nil}
        _ -> nil
      end)

    Phoenix.PubSub.broadcast(
      Loom.PubSub,
      Loom.Agent.turns_topic(),
      {:turn_ended, state.id, %{title: state.title, outcome: outcome}}
    )

    state
  end

  # Announce what the turn left in the output directory. Before the turn's own
  # closing event, so the card sits with the reply that made the files.
  defp collect_outputs(state) do
    now = Output.snapshot(state.id)
    state = %{state | media: Media.summary(state.id, now)}

    case Output.changes(state.outputs, now) do
      %{files: []} -> %{state | outputs: now}
      payload -> emit(%{state | outputs: now}, :output_files, payload)
    end
  end

  # ── Keeping the backend warm ────────────────────────────────────────────

  defp cancel_release(%{release_timer: nil} = state), do: state

  defp cancel_release(state) do
    Process.cancel_timer(state.release_timer)
    %{state | release_timer: nil}
  end

  defp release_backend(%{handle: nil} = state), do: %{state | reload_after_turn: false}

  defp release_backend(state) do
    state = cancel_release(state)
    {:ok, handle} = Backend.impl(state.backend).release(state.handle)
    %{state | handle: handle, reload_after_turn: false}
  end

  defp schedule_release(%{reload_after_turn: true} = state), do: release_backend(state)

  defp schedule_release(state) do
    state = cancel_release(state)
    %{state | release_timer: Process.send_after(self(), :release_backend, idle_release_ms())}
  end

  defp idle_release_ms,
    do: Application.get_env(:loom, Loom.Agent, [])[:idle_release_ms] || @idle_release_ms

  defp record_usage(state, payload) do
    %{
      state
      | usage: payload[:usage] || state.usage,
        context_tokens: payload[:context_tokens] || state.context_tokens,
        context_window: payload[:context_window] || state.context_window
    }
  end

  # ── Events ──────────────────────────────────────────────────────────────

  defp emit(state, kind, payload) do
    seq = state.seq + 1

    event = %{
      seq: seq,
      at: System.system_time(:millisecond),
      kind: kind,
      payload: payload
    }

    Store.append_event(state.logs, event)
    Phoenix.PubSub.broadcast(Loom.PubSub, topic(state.id), {:agent_event, state.id, event})

    {transcript, truncated_before} = retain([event | state.transcript], state.truncated_before)
    state = %{state | seq: seq, transcript: transcript, truncated_before: truncated_before}

    cond do
      not activity?(event) ->
        state

      # A message moves the session to the top of the list at once. Turn ends
      # change the status and are announced by that anyway.
      kind == :user ->
        state = %{state | last_active_at: event.at}
        announce(state)
        state

      true ->
        %{state | last_active_at: event.at}
    end
  end

  defp last_active(transcript) do
    Enum.find_value(transcript, fn event -> activity?(event) && event.at end)
  end

  defp activity?(%{kind: :turn_done, payload: %{reason: :restarted}}), do: false
  defp activity?(%{kind: kind}), do: kind in @activity

  defp retain(transcript, truncated_before) do
    if length(transcript) > @transcript_limit do
      kept = Enum.take(transcript, @transcript_limit)
      oldest = List.last(kept)
      {kept, max(truncated_before || 0, oldest.seq - 1)}
    else
      {transcript, truncated_before}
    end
  end

  # Every transition is broadcast and written to the header.
  #
  # The broadcast is what lets a second device show the right thing: a phone
  # that joins mid-turn learns the status from the snapshot, but from then on
  # `starting → running → idle` only reaches it as events. The header write is
  # what a restart reads to decide whether the session was mid-turn.
  defp set_status(state, status) do
    if state.status == status do
      state
    else
      previous = state.status

      state =
        emit(%{state | status: status}, :status, %{status: status})
        |> mark_ended(previous)

      persist_meta(state)
      state
    end
  end

  # A turn's end, however it ended, is what there is to read. Its status event
  # is the seq that marks it.
  defp mark_ended(state, previous) do
    if state.status == :idle and previous in @busy,
      do: %{state | ended_seq: state.seq},
      else: state
  end

  defp unread?(state), do: state.ended_seq > state.seen_seq

  # Every header write is also a sidebar update: the header is exactly what
  # the session list shows, so the two change together. See `announce/1`.
  defp persist_meta(state) do
    write_meta(state)
    announce(state)
  end

  # Not from `terminate/2`, which only writes. A session going away is announced
  # by `Loom.Agent.stop_session/1` as a removal, and a summary sent on the way
  # out would race it.
  #
  # The same header goes into this session's registry value, which is what
  # `info/1` and the session list read: what they return is exactly what the
  # lobby was last told, and reading it never waits on this process.
  defp announce(state) do
    meta = meta(state)
    index(meta)
    Phoenix.PubSub.broadcast(Loom.PubSub, Loom.Agent.lobby_topic(), {:agent_summary, meta})
  end

  # Only the registered process can set its value, and its value goes with it.
  defp index(meta), do: Registry.update_value(Loom.Agent.Registry, meta.id, fn _ -> meta end)

  defp write_meta(state) do
    base = %{
      id: state.id,
      backend: state.backend,
      title: state.title,
      directory: state.directory,
      created_at: state.created_at,
      status: state.status,
      seq: state.seq,
      usage: state.usage,
      context_tokens: state.context_tokens,
      context_window: state.context_window,
      turns: state.turns,
      seen_seq: state.seen_seq,
      ended_seq: state.ended_seq
    }

    # The handle is opaque, so the backend decides what identifies its
    # conversation. Whatever it returns comes straight back on resume.
    backend_fields =
      if state.handle, do: Backend.impl(state.backend).persist(state.handle), else: %{}

    Store.write_meta(state.id, Map.merge(base, backend_fields))
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  # Name the session after its first message. Without this a session list shows
  # nothing but opaque ids, and the alternative — joining every session to read
  # its transcript — defeats the point of a cheap header read.
  defp maybe_title(%{title: nil} = state, text) when is_binary(text) do
    title =
      text
      |> String.split("\n", parts: 2)
      |> List.first()
      |> String.trim()
      |> String.slice(0, @title_limit)

    if title == "", do: state, else: %{state | title: title}
  end

  defp maybe_title(state, _text), do: state

  # Claude Code and Codex sessions may have one; see `Loom.Agent.Profiles`.
  defp profile(%{profile: profile}) when is_binary(profile), do: profile
  defp profile(_handle), do: nil

  defp meta(state) do
    %{
      id: state.id,
      backend: state.backend,
      backend_label: Backend.label(state.backend, profile(state.handle)),
      profile: profile(state.handle),
      # The model picked in the composer, or nil for the backend's default.
      model: Map.get(state.handle || %{}, :model),
      title: state.title,
      directory: state.directory,
      created_at: state.created_at,
      last_active_at: state.last_active_at,
      status: state.status,
      usage: state.usage,
      context_tokens: state.context_tokens,
      context_window: state.context_window,
      turns: state.turns,
      # A turn ended that nobody has looked at since; see `seen/2`.
      unread: unread?(state),
      # Orders summaries: the lobby can deliver one that is older than the
      # list a client just joined with, and `seq` says which is newer.
      seq: state.seq,
      media: state.media
    }
  end
end
