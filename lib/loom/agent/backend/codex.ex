defmodule Loom.Agent.Backend.Codex do
  @moduledoc """
  Codex as the engine: a thread on the shared `codex app-server`.

  The mirror image of `Loom.Agent.Backend.ClaudeCode`. There, a turn is a process
  we spawn and kill; here it is a pair of JSON-RPC calls into a server that was
  already running and will outlive the turn. `Loom.Agent.Codex.Server` owns that
  process and routes notifications here by `threadId`.

  ## Block identity comes for free

  Codex names every item (`msg_…`, `rs_…`) and repeats that id on each delta, so
  the id *is* the block id — no per-turn qualifier, unlike the SSE `index` Claude
  Code reports, which is only unique within one response.

  ## Tool calls are items, not a separate concept

  A shell command, a patch, an MCP call and a web search all arrive as
  `item/started` then `item/completed` with a different `type`. They map onto the
  existing `:tool_use` / `:tool_result` event pair, so the UI needs no new cards.

  ## Streaming tool output

  `outputDelta` notifications become `:tool_output` deltas carrying the raw
  chunk, keyed by the same `block_id` as the tool card. A long build therefore
  shows progress instead of looking hung, and `item/completed` replaces the
  accumulated text with the authoritative `:tool_result` — the same
  placeholder-then-replace shape text blocks already use.

  Progress notifications that are structured rather than textual
  (`item/mcpToolCall/progress`) are serialised generically. Showing the raw JSON
  beats dropping it: the point of streaming is to prove something is happening,
  and a shape we have not special-cased is still evidence of that.

  ## Compaction and usage are reported, not implemented

  Compaction is the backend's: a `contextCompaction` item is forwarded as an
  event, and `/compact` typed by the user becomes `thread/compact/start` — the
  app-server does not run slash commands itself. `thread/tokenUsage/updated`
  gives the numbers outright — including the model's context window, which Codex
  reports and Claude Code only hints at. This is the part of the old design that
  the backend does for us.

  The notification carries both `last` and `total`, and only `last` is the
  context. Measured on a four-step shell task:

      after echo a   last.input=15154   total.total=15216
      after echo b   last.input=15264   total.total=30519
      after echo c   last.input=15351   total.total=45909
      after echo d   last.input=15436   total.total=61384
      final          last.input=15522   total.total=76954

  The conversation was ~15.5K the whole time; `total` accumulates every API call
  in the turn, because each tool call re-reads the cached prefix.
  """

  @behaviour Loom.Agent.Backend

  require Logger

  alias Loom.Agent.Backend
  alias Loom.Agent.Codex.Server
  alias Loom.Agent.Profiles

  @impl Backend
  def start(_session_id, meta) do
    cwd = Backend.meta_get(meta, :codex_cwd) || default_cwd()

    %{
      new(nil, Backend.meta_get(meta, :instructions), cwd)
      | profile: profile_of(meta),
        model: Backend.meta_get(meta, :model)
    }
    |> open_thread()
  end

  defp open_thread(handle) do
    with {:ok, opts} <- thread_opts(handle),
         {:ok, thread_id} <- Server.start_thread([cwd: handle.cwd] ++ opts) do
      {:ok, %{handle | thread_id: thread_id}}
    else
      {:error, reason} -> {:error, describe_error(reason)}
    end
  end

  defp profile_of(meta) do
    case Backend.meta_get(meta, :codex_profile) do
      name when is_binary(name) -> name
      _ -> nil
    end
  end

  # Given on thread/start and on every resume, including the silent one after an
  # app-server respawn, so the thread is never running without them.
  #
  # A profile's provider goes in the request rather than in config.toml, key and
  # all. Measured on 0.162.1: threads on one app-server each keep their own; the
  # key is written nowhere under CODEX_HOME, only the provider's name; and a
  # resume without it fails with "Model provider … not found" rather than
  # falling back. Not `env_key`: the agent's shell snapshot exports the
  # app-server's whole environment. The model is given too, since the machine's
  # default is one only its own provider knows.
  defp thread_opts(%{profile: nil} = handle),
    do: {:ok, [developer_instructions: handle.instructions]}

  defp thread_opts(handle) do
    with {:ok, profile} <- Profiles.codex(handle.profile) do
      provider = %{
        "name" => handle.profile,
        "base_url" => profile.base_url,
        "experimental_bearer_token" => profile.api_key,
        "wire_api" => "responses",
        "http_headers" => profile.headers
      }

      {:ok,
       [
         developer_instructions: handle.instructions,
         model: model(handle) || hd(profile.models),
         provider: %{
           "modelProvider" => handle.profile,
           "config" => %{"model_providers" => %{handle.profile => provider}}
         }
       ]}
    end
  end

  @impl Backend
  def resume(_session_id, meta) do
    case Backend.meta_get(meta, :codex_thread_id) do
      id when is_binary(id) -> resume_thread(id, meta)
      _ -> {:error, "no codex_thread_id recorded for this session"}
    end
  end

  defp resume_thread(id, meta) do
    cwd = Backend.meta_get(meta, :codex_cwd) || default_cwd()

    handle = %{
      new(id, Backend.meta_get(meta, :instructions), cwd)
      | profile: profile_of(meta),
        model: Backend.meta_get(meta, :model),
        # A turn id recorded before a restart refers to a turn that is no longer
        # running — the server would reject an interrupt for it anyway.
        turn_id: Backend.meta_get(meta, :codex_turn_id)
    }

    # Not attaching is no reason for the session not to exist. Failing here
    # failed the session's `init`, and a session restarted after a crash then
    # used up its supervisor's restarts in milliseconds and took every other
    # session down with it (or, at boot, simply vanished from the list). A
    # stale handle reattaches on the next turn, which reports the error if it
    # still cannot.
    case reattach(handle) do
      {:ok, handle} ->
        {:ok, handle}

      {:error, reason} ->
        Logger.warning(
          "Codex: cannot reattach thread #{id} yet (#{inspect(reason)}); will on the next turn"
        )

        {:ok, %{handle | stale?: true}}
    end
  end

  defp reattach(handle) do
    with {:ok, opts} <- thread_opts(handle),
         {:ok, _} <- Server.resume_thread(handle.thread_id, opts) do
      {:ok, handle}
    else
      {:error, reason} ->
        if unborn?(reason),
          do: reopen(handle),
          else: {:error, describe_error(reason)}
    end
  end

  # A thread is only written to disk by its first turn. One that was opened and
  # never used — a session created, then loom restarted or reloaded before
  # anything was sent — cannot be resumed: "no rollout found for thread id".
  # Nothing is lost by opening a new one, and without that the session could
  # never run a turn again.
  defp unborn?(reason) when is_binary(reason), do: reason =~ "no rollout found"
  defp unborn?(_reason), do: false

  defp reopen(handle) do
    Logger.warning(
      "Codex: thread #{handle.thread_id} never ran a turn and cannot be resumed; opening a new one"
    )

    open_thread(%{handle | turn_id: nil})
  end

  defp new(thread_id, instructions, cwd) do
    %{
      thread_id: thread_id,
      instructions: instructions,
      # Kept for `reopen/1`, which needs it long after the header was read.
      cwd: cwd,
      # Which `Loom.Agent.Profiles` file names the provider, or nil for the
      # machine's own. Fixed for the life of the session.
      profile: nil,
      turn_id: nil,
      # Picked in the composer, or nil for the app-server's default. Sent with
      # every turn rather than once: `turn/start` takes it per call, and a
      # thread reopened or reattached after a respawn then needs nothing more.
      model: nil,
      # Stopped before `turn/started` named the turn (a compaction): the
      # interrupt goes out as soon as it does.
      interrupt_pending?: false,
      stale?: false,
      tools: %{},
      usage: nil,
      context_tokens: 0,
      context_window: nil
    }
  end

  @impl Backend
  def run_turn(%{thread_id: nil}, _text), do: {:error, "no codex thread"}

  # The app-server was respawned under us, so it has never heard of this thread.
  # Reattaching before starting the turn is what makes a restart invisible to
  # the user beyond the one turn that died.
  def run_turn(%{stale?: true} = handle, text) do
    with {:ok, handle} <- reattach(%{handle | stale?: false}), do: run_turn(handle, text)
  end

  def run_turn(handle, text) when is_binary(text) do
    if compact?(text), do: compact(handle), else: start_turn(handle, text)
  end

  defp start_turn(handle, text) do
    case Server.start_turn(handle.thread_id, text, model: model(handle)) do
      {:ok, turn_id} ->
        {:ok, %{handle | turn_id: turn_id, interrupt_pending?: false, tools: %{}}}

      # The app-server restarted before `{:codex_reloaded, _}` reached us.
      {:error, :not_attached} ->
        run_turn(%{handle | stale?: true}, text)

      {:error, reason} ->
        {:error, describe_error(reason)}
    end
  end

  # The response carries no turn id; `turn/started` supplies it, as it does for
  # a normal turn, so `interrupt/1` works on a compaction too.
  defp compact(handle) do
    case Server.compact(handle.thread_id) do
      {:ok, _} -> {:ok, %{handle | turn_id: nil, interrupt_pending?: false, tools: %{}}}
      {:error, :not_attached} -> run_turn(%{handle | stale?: true}, "/compact")
      {:error, reason} -> {:error, describe_error(reason)}
    end
  end

  # Unlike Claude Code, the app-server does not run slash commands: `/compact`
  # sent as a turn is read by the model as text (measured: it replied "OK" and
  # nothing was compacted). So the exact command is turned into the RPC.
  # Anything else — `/compact` inside a longer message, say — stays text.
  defp compact?(text), do: String.trim(text) == "/compact"

  @impl Backend
  def steer(%{turn_id: nil}, _text, _ref) do
    # No turn to join.
    {:error, "no running codex turn to steer"}
  end

  def steer(handle, text, _ref) when is_binary(text) do
    if compact?(text) do
      # A compaction cannot join a turn, and sent as a steer it would be read
      # as text.
      {:error, "compaction waits for the running turn"}
    else
      # `expectedTurnId` makes this safe: if the turn ended between the session
      # deciding to steer and this call landing, the server refuses rather than
      # delivering the message into the next turn.
      case Server.steer(handle.thread_id, handle.turn_id, text) do
        {:ok, _} -> {:ok, handle}
        {:error, reason} -> {:error, describe_error(reason)}
      end
    end
  end

  @impl Backend
  def release(handle) do
    # Nothing to release: the app-server is shared by every session and lives as
    # long as the node, so there is no per-session process to reclaim.
    {:ok, handle}
  end

  # `turn/interrupt` needs the turn's id, which a compaction only gets from
  # `turn/started`. Until then the stop is held, so it is never lost.
  @impl Backend
  def interrupt(%{turn_id: nil} = handle), do: {:ok, %{handle | interrupt_pending?: true}}

  def interrupt(handle) do
    case Server.interrupt(handle.thread_id, handle.turn_id) do
      {:ok, _} -> {:ok, handle}
      {:error, reason} -> {:error, describe_error(reason)}
    end
  end

  @impl Backend
  def persist(handle) do
    %{
      codex_thread_id: handle.thread_id,
      codex_turn_id: handle.turn_id,
      codex_profile: Map.get(handle, :profile),
      model: model(handle)
    }
  end

  @impl Backend
  def installed? do
    exe = Application.get_env(:loom, Loom.Agent, [])[:codex_cli] || "codex"
    System.find_executable(exe) != nil
  end

  # A profile's own list, the first its default: `model/list` only knows the
  # machine's provider. Empty if the file has gone; turns say why.
  @impl Backend
  def models(profile) when is_binary(profile) do
    case Profiles.codex(profile) do
      {:ok, %{models: models}} ->
        for id <- models, do: %{id: id, label: id}

      {:error, _} ->
        []
    end
  end

  # What the app-server offers, in its own order, which puts the default first.
  # Empty when it is down: there is nothing to switch to then anyway.
  def models(nil) do
    case Server.request("model/list", %{}) do
      {:ok, %{"data" => models}} ->
        listed = for %{"id" => _} = m <- models, m["hidden"] != true, do: m

        Backend.first(
          for(m <- listed, do: %{id: m["id"], label: m["displayName"] || m["id"]}),
          Enum.find_value(listed, &(&1["isDefault"] == true && &1["id"]))
        )

      _ ->
        []
    end
  end

  @impl Backend
  def set_model(handle, model), do: {:ok, Map.put(handle, :model, model)}

  # Handles from before models could be picked.
  defp model(handle), do: Map.get(handle, :model)

  @impl Backend
  def stop(%{thread_id: nil}), do: :ok

  def stop(handle) do
    # Releasing drops the writer lock. Skipping it is what leaves a thread
    # unopenable until the lock file is deleted by hand.
    Server.release(handle.thread_id)
    :ok
  end

  defp default_cwd do
    Application.get_env(:loom, Loom.Agent, [])[:workspace] || System.user_home!()
  end

  defp describe_error(:server_down), do: "the codex app-server stopped"
  defp describe_error(reason) when is_binary(reason), do: reason
  defp describe_error(reason), do: inspect(reason)

  # ── Decoding ──────────────────────────────────────────────────────────────

  @impl Backend
  def decode(%{thread_id: thread_id} = handle, {:codex, thread_id, message}) do
    params = message["params"] || %{}

    if other_turn?(handle, message["method"], params) do
      {:ok, handle, []}
    else
      {handle, out} = translate(handle, message["method"], params)
      {:ok, handle, out}
    end
  end

  # The app-server died. The turn is gone and so is the server's knowledge of
  # this thread; `stale?` makes the next turn reattach first.
  def decode(%{thread_id: thread_id} = handle, {:codex_down, thread_id}) do
    {:ok, %{handle | turn_id: nil, interrupt_pending?: false, stale?: true},
     [{:ended, :failed, %{reason: "the codex app-server restarted mid-turn"}}]}
  end

  # Restarted on purpose, with no turn running (`Server.reload/0`): nothing to
  # report, just reattach before the next turn.
  def decode(%{thread_id: thread_id} = handle, {:codex_reloaded, thread_id}) do
    {:ok, %{handle | stale?: true}, []}
  end

  def decode(_handle, _message), do: :ignore

  # Only the current turn's notifications are this turn's. A stopped turn's
  # shell command keeps running and reports 16–18 s later under the old
  # `turnId` (measured); taken as ours, it would land in whatever came next.
  # `turn/started` with no turn yet is how a compaction names its own.
  defp other_turn?(%{turn_id: nil}, "turn/started", _params), do: false

  defp other_turn?(handle, _method, params) do
    case params["turnId"] || get_in(params, ["turn", "id"]) do
      nil -> false
      turn_id -> turn_id != handle.turn_id
    end
  end

  defp translate(handle, "turn/started", params) do
    turn_id = get_in(params, ["turn", "id"])
    handle = %{handle | turn_id: turn_id} |> send_pending_interrupt()
    {handle, [{:started, %{backend_ref: turn_id}}]}
  end

  defp translate(handle, "turn/completed", params) do
    status = get_in(params, ["turn", "status"])
    handle = %{handle | turn_id: nil, interrupt_pending?: false}

    cond do
      status == "interrupted" ->
        {handle, [{:ended, :interrupted, %{usage: handle.usage}}]}

      status == "failed" ->
        {handle, [{:ended, :failed, %{reason: turn_error(params)}}]}

      true ->
        {handle, [{:ended, :completed, done_payload(handle)}]}
    end
  end

  defp translate(handle, "thread/tokenUsage/updated", params) do
    usage = params["tokenUsage"] || %{}

    {%{
       handle
       | usage: usage,
         # `last`, never `total` — see the moduledoc.
         context_tokens: context_of(usage) || handle.context_tokens,
         context_window: usage["modelContextWindow"] || handle.context_window
     }, []}
  end

  defp translate(handle, "item/started", %{"item" => item}) do
    item_started(handle, item["type"], item)
  end

  defp translate(handle, "item/completed", %{"item" => item}) do
    item_completed(handle, item["type"], item)
  end

  defp translate(handle, method, params)
       when method in [
              "item/commandExecution/outputDelta",
              "item/fileChange/outputDelta",
              "process/outputDelta",
              "command/exec/outputDelta"
            ] do
    {handle, [{:delta, %{block_id: params["itemId"], type: :tool_output, chunk: chunk(params)}}]}
  end

  defp translate(handle, "item/mcpToolCall/progress", params) do
    # No text field to take, so `chunk/1` falls through to serialising what is
    # left after the routing keys — which is the progress itself.
    {handle, [{:delta, %{block_id: params["itemId"], type: :tool_output, chunk: chunk(params)}}]}
  end

  defp translate(handle, "item/agentMessage/delta", params) do
    {handle, [{:delta, %{block_id: params["itemId"], type: :text, chunk: params["delta"]}}]}
  end

  defp translate(handle, method, params)
       when method in ["item/reasoning/textDelta", "item/reasoning/summaryTextDelta"] do
    {handle, [{:delta, %{block_id: params["itemId"], type: :thinking, chunk: params["delta"]}}]}
  end

  # Measured on 0.162.1 against a provider answering 503: one `error` per
  # retry with `willRetry: true` ("Reconnecting... 1/5"), a last one with
  # `willRetry: false`, then `turn/completed` as `failed` with the same error.
  # Only that last step ends the turn: taken as a failure, the first retry
  # ended it while Codex was still trying, and every later one failed it again.
  defp translate(handle, "error", %{"willRetry" => true} = params) do
    error = params["error"] || %{}
    {attempt, max} = retry_count(error["message"])

    {handle,
     [
       {:event, :api_retry,
        %{
          attempt: attempt,
          max_retries: max,
          delay_ms: nil,
          status: http_status(error["codexErrorInfo"]),
          error: nil
        }}
     ]}
  end

  defp translate(handle, "error", %{"turnId" => turn_id}) when is_binary(turn_id),
    do: {handle, []}

  # Not about a turn, so no `turn/completed` will say it.
  defp translate(handle, "error", params) do
    reason = get_in(params, ["error", "message"]) || params["message"] || inspect(params)
    {handle, [{:ended, :failed, %{reason: reason}}]}
  end

  defp translate(handle, method, params) when method in ["warning", "guardianWarning"] do
    Logger.warning("Codex warning: #{params["summary"] || inspect(params)}")
    {handle, []}
  end

  # Everything else — status changes, queue changes, MCP startup, plan updates,
  # realtime audio — is either redundant with the events above or has no place
  # in this UI. Dropped rather than guessed at.
  defp translate(handle, _method, _params), do: {handle, []}

  defp send_pending_interrupt(%{interrupt_pending?: true} = handle) do
    case interrupt(%{handle | interrupt_pending?: false}) do
      {:ok, handle} ->
        handle

      {:error, reason} ->
        Logger.warning("Codex: could not send the held interrupt: #{reason}")
        %{handle | interrupt_pending?: false}
    end
  end

  defp send_pending_interrupt(handle), do: handle

  # A compaction reports `last` with every input field 0 (measured), which is
  # "no API call", not "empty context". Keep the old figure until the next turn
  # measures the compacted one, as Claude Code's side does.
  defp context_of(usage) do
    case get_in(usage, ["last", "inputTokens"]) do
      tokens when is_integer(tokens) and tokens > 0 -> tokens
      _ -> nil
    end
  end

  # `delta` is the usual field; some notifications carry `chunk` or a nested
  # object instead. Anything unrecognised is serialised rather than swallowed.
  defp chunk(%{"delta" => delta}) when is_binary(delta), do: delta
  defp chunk(%{"chunk" => chunk}) when is_binary(chunk), do: chunk
  defp chunk(params), do: describe(Map.drop(params, ["threadId", "turnId", "itemId"]))

  defp done_payload(handle) do
    %{
      stop_reason: "end_turn",
      usage: handle.usage,
      context_tokens: handle.context_tokens,
      context_window: handle.context_window
    }
  end

  defp retry_count(message) when is_binary(message) do
    case Regex.run(~r/(\d+)\s*\/\s*(\d+)/, message) do
      [_, attempt, max] -> {String.to_integer(attempt), String.to_integer(max)}
      nil -> {nil, nil}
    end
  end

  defp retry_count(_message), do: {nil, nil}

  # `{"responseStreamDisconnected": {"httpStatusCode": 503}}`, keyed by kind.
  defp http_status(%{} = info) do
    Enum.find_value(info, fn
      {_kind, %{"httpStatusCode" => status}} -> status
      _ -> nil
    end)
  end

  defp http_status(_info), do: nil

  defp turn_error(params) do
    case get_in(params, ["turn", "error"]) do
      nil -> "the turn failed with no reason given"
      %{"message" => message} -> message
      other -> inspect(other)
    end
  end

  # ── Items ─────────────────────────────────────────────────────────────────

  defp item_started(handle, "agentMessage", item) do
    {handle, [{:delta, %{block_id: item["id"], type: :block_start, block_type: :text}}]}
  end

  defp item_started(handle, "reasoning", item) do
    {handle, [{:delta, %{block_id: item["id"], type: :block_start, block_type: :thinking}}]}
  end

  defp item_started(handle, type, item) when type in ~w(commandExecution fileChange mcpToolCall
                                                        webSearch dynamicToolCall) do
    name = tool_name(type, item)
    handle = %{handle | tools: Map.put(handle.tools, item["id"], name)}

    {handle,
     [
       {:delta, %{block_id: item["id"], type: :tool_use_start, name: name, id: item["id"]}},
       {:event, :tool_use,
        %{id: item["id"], block_id: item["id"], name: name, input: tool_input(type, item)}}
     ]}
  end

  # `userMessage` is our own text echoed back. It is already in the transcript.
  # `contextCompaction` is reported when it completes; see `item_completed/3`.
  defp item_started(handle, _type, _item), do: {handle, []}

  defp item_completed(handle, "agentMessage", item) do
    {handle,
     [
       {:delta, %{block_id: item["id"], type: :block_end}},
       {:event, :assistant_text, %{block_id: item["id"], text: item["text"] || ""}}
     ]}
  end

  defp item_completed(handle, "reasoning", item) do
    {handle,
     [
       {:delta, %{block_id: item["id"], type: :block_end}},
       {:event, :thinking, %{block_id: item["id"], text: reasoning_text(item)}}
     ]}
  end

  defp item_completed(handle, type, item) when type in ~w(commandExecution fileChange mcpToolCall
                                                          webSearch dynamicToolCall) do
    {handle,
     [
       {:event, :tool_result,
        %{
          id: item["id"],
          name: Map.get(handle.tools, item["id"], tool_name(type, item)),
          status: if(failed?(item), do: :error, else: :ok),
          output: tool_output(type, item)
        }}
     ]}
  end

  # What `thread/compact/start` (or an automatic compaction) produces. This
  # replaced the `thread/compacted` notification, which the schema now marks
  # deprecated and 0.162 no longer sends (measured).
  defp item_completed(handle, "contextCompaction", _item) do
    {handle, [{:event, :compacted, %{}}]}
  end

  defp item_completed(handle, _type, _item), do: {handle, []}

  defp failed?(%{"status" => status}) when status in ["failed", "error"], do: true
  defp failed?(%{"exitCode" => code}) when is_integer(code) and code != 0, do: true
  defp failed?(%{"error" => error}) when not is_nil(error), do: true
  defp failed?(_item), do: false

  defp tool_name("commandExecution", _item), do: "shell"
  defp tool_name("fileChange", _item), do: "apply_patch"
  defp tool_name("webSearch", _item), do: "web_search"
  defp tool_name("mcpToolCall", item), do: item["tool"] || "mcp"
  defp tool_name("dynamicToolCall", item), do: item["tool"] || "tool"
  defp tool_name(type, _item), do: type

  defp tool_input("commandExecution", item) do
    %{"command" => item["command"], "cwd" => item["cwd"]}
  end

  defp tool_input("fileChange", item), do: %{"changes" => item["changes"]}
  defp tool_input("webSearch", item), do: %{"query" => item["query"]}
  defp tool_input("mcpToolCall", item), do: item["arguments"] || %{}
  defp tool_input(_type, item), do: item["arguments"] || %{}

  defp tool_output("commandExecution", item), do: item["aggregatedOutput"] || ""
  defp tool_output("webSearch", item), do: describe(item["results"])
  defp tool_output("mcpToolCall", item), do: describe(item["error"] || item["result"])
  defp tool_output("fileChange", item), do: describe(item["changes"])
  defp tool_output(_type, item), do: describe(item["result"])

  # Reasoning text lives in `summary` or `content`, both arrays of blocks whose
  # shape varies by model. Pull out whatever text is there rather than
  # pattern-matching one variant and silently showing nothing for the rest.
  defp reasoning_text(item) do
    (List.wrap(item["summary"]) ++ List.wrap(item["content"]))
    |> Enum.map(&block_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp block_text(%{"text" => text}) when is_binary(text), do: text
  defp block_text(text) when is_binary(text), do: text
  defp block_text(_other), do: ""

  defp describe(nil), do: ""
  defp describe(text) when is_binary(text), do: text

  defp describe(list) when is_list(list) do
    Enum.map_join(list, "\n", fn
      %{"text" => text} when is_binary(text) -> text
      %{"title" => title, "url" => url} -> "#{title} — #{url}"
      other -> inspect(other)
    end)
  end

  defp describe(map) when is_map(map) do
    case map do
      %{"message" => message} when is_binary(message) -> message
      %{"content" => content} -> describe(content)
      other -> inspect(other)
    end
  end

  defp describe(other), do: inspect(other)
end
