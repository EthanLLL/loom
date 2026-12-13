defmodule LoomWeb.AgentChannel do
  @moduledoc """
  One channel per *attachment* to an agent session, not per session — several
  devices join `agent:<id>` at once and all of them both receive and send.

  Client → server:
    - "submit"    : %{"text" => _, "client_msg_id" => _, "files" => [%{"path" => _}]}
    - "interrupt" : %{}
    - "seen"      : %{"seq" => _}, the newest event this device has had on
                    screen; no reply. See `Loom.Agent.Session.seen/2`.

  Server → client:
    - "event" : one transcript event, `%{seq:, at:, kind:, payload:}`

  Join replies with everything after the client's `since_seq`, so a phone
  opening cold passes 0 and gets the transcript, while a laptop reconnecting
  passes its last seq and gets only the gap. A cold join gets only the newest
  events that fit in `@join_bytes`, with `truncated_before` moved up to match;
  the rest is a `history` page away. Measured by size, not count: one long
  tool output can make 500 events megabytes, and on a slow line a reply that
  takes longer than the client's join timeout never gets in, since every retry
  queues behind the last on the same socket. A rejoin is not cut: the client
  keeps what it holds and appends, so a cut would leave a hole.

  Nothing here holds session state: the `Loom.Agent.Session` process owns it and
  broadcasts on PubSub, so a channel crash or a closed tab costs nothing.
  """
  use Phoenix.Channel

  alias Loom.Agent

  # Events per history page, and the most one request may ask for.
  @history_page 200
  @history_max 500

  # What a cold join's events may add up to (`:erlang.external_size/1`, close
  # to their JSON). The newest event always goes, however big.
  @join_bytes 256 * 1024

  @impl true
  def join("agent:" <> id, params, socket) do
    if Agent.exists?(id) do
      since_seq = params |> Map.get("since_seq", 0) |> normalize_seq()
      device = Map.get(params, "device", "unknown")

      {:ok, snapshot} = Agent.attach(id, since_seq)
      snapshot = cap(snapshot, since_seq)

      # No `Phoenix.PubSub.subscribe/2` here: `Phoenix.Channel.Server` already
      # subscribed this process to `"agent:<id>"` on the endpoint's PubSub
      # before `join/3` ran, and the session broadcasts on exactly that topic.
      # Subscribing again put two entries in the registry for one process, so
      # every broadcast was delivered twice. Events survived it — the client
      # drops any `seq` it has already seen — but deltas are appended, so the
      # doubling interleaved streamed text with itself.
      #
      # That subscription being in place *before* the snapshot is a feature: an
      # event emitted in between arrives as a broadcast the client then ignores
      # by seq, which is strictly better than a gap.
      {:ok, snapshot, socket |> assign(:session_id, id) |> assign(:device, device)}
    else
      {:error, %{reason: "unknown_session"}}
    end
  end

  @impl true
  def handle_in("submit", %{"text" => text} = params, socket) when is_binary(text) do
    case Agent.submit(socket.assigns.session_id, text,
           origin: socket.assigns.device,
           client_msg_id: Map.get(params, "client_msg_id"),
           files: file_paths(params)
         ) do
      {:ok, disposition} -> {:reply, {:ok, %{status: disposition}}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  def handle_in("submit", _params, socket) do
    {:reply, {:error, %{reason: "submit requires a `text` string"}}, socket}
  end

  # A request: the turn's end reaches the client as events once the backend
  # reports it.
  def handle_in("interrupt", _params, socket) do
    case Agent.interrupt(socket.assigns.session_id) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  def handle_in("rename", %{"title" => title}, socket) when is_binary(title) do
    case Agent.rename(socket.assigns.session_id, title) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  def handle_in("seen", %{"seq" => seq}, socket) when is_integer(seq) do
    Agent.seen(socket.assigns.session_id, seq)
    {:noreply, socket}
  end

  # Pages of the transcript on disk, beyond what the session keeps in memory:
  # earlier messages as the reader scrolls up, and the stretch a search hit
  # lands in. Read here, in the channel's process, straight from the file; the
  # session is not asked and holds none of it.
  def handle_in("history", params, socket) do
    limit = params |> Map.get("limit", @history_page) |> clamp_limit()
    id = socket.assigns.session_id

    case params do
      %{"before" => seq} when is_integer(seq) ->
        {events, more} = Agent.Store.events_before(id, seq, limit)
        {:reply, {:ok, %{events: events, more: more}}, socket}

      %{"from" => seq} when is_integer(seq) ->
        {events, more} = Agent.Store.events_from(id, seq, limit)
        {:reply, {:ok, %{events: events, more: more}}, socket}

      _ ->
        {:reply, {:error, %{reason: "history takes an integer `before` or `from`"}}, socket}
    end
  end

  @impl true
  def handle_info({:agent_event, _id, event}, socket) do
    push(socket, "event", event)
    {:noreply, socket}
  end

  # Transient streaming chunks. No `seq`, not persisted, never replayed: a
  # client appends them to the placeholder named by `block_id` and throws the
  # buffer away when the authoritative event for that `block_id` arrives (or on
  # reconnect). That is what makes a dropped stream cost nothing.
  def handle_info({:agent_delta, _id, delta}, socket) do
    push(socket, "delta", delta)
    {:noreply, socket}
  end

  defp cap(%{events: events} = snapshot, 0) do
    case events |> Enum.reverse() |> newest_within(@join_bytes, []) do
      ^events -> snapshot
      [first | _] = kept -> %{snapshot | events: kept, truncated_before: first.seq - 1}
    end
  end

  defp cap(snapshot, _since_seq), do: snapshot

  # Newest first in, oldest first out.
  defp newest_within([], _budget, kept), do: kept

  defp newest_within([event | older], budget, kept) do
    size = :erlang.external_size(event)

    if kept != [] and size > budget,
      do: kept,
      else: newest_within(older, budget - size, [event | kept])
  end

  defp clamp_limit(n) when is_integer(n), do: n |> max(1) |> min(@history_max)
  defp clamp_limit(_), do: @history_page

  defp normalize_seq(seq) when is_integer(seq) and seq >= 0, do: seq
  defp normalize_seq(_), do: 0

  # Attachments arrive as the objects `POST /api/agents/:id/files` returned, but
  # only the path is trusted input to anything — and the session checks even
  # that against its own files directory before the model hears about it.
  @doc false
  # Also what `POST /api/agents/:id/submit` reads its `files` with.
  def file_paths(%{"files" => files}) when is_list(files) do
    Enum.flat_map(files, fn
      %{"path" => path} when is_binary(path) -> [path]
      path when is_binary(path) -> [path]
      _ -> []
    end)
  end

  def file_paths(_params), do: []
end
