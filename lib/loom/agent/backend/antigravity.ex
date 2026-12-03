defmodule Loom.Agent.Backend.Antigravity do
  @moduledoc """
  Google Antigravity as the engine: one `agy acp` process per session, spoken
  to in the Agent Client Protocol over stdin/stdout like Kiro, and let go when
  the session idles. See `docs/backends.md` for the measurements (agy 1.5.21).

  ## One process per session

  `agy` is a single Go binary, ~240 MB resident once a session is open and
  ~280 MB after a few turns. `session/resume` reattaches a conversation in
  about a second from `~/.gemini/antigravity-cli/conversations` without
  replaying it, so a session gets its own process, started on the first turn
  and killed by `release/1`, as for Claude Code and Kiro.

  ## Handshake

      :initializing ─init reply→ :opening ─new/resume reply→ :ready

  as in `Loom.Agent.Backend.Kiro`. A resume that fails (a conversation that
  never ran a prompt was never written) opens a new one.

  ## Loom's instructions

  agy advertises `_meta.antigravity.systemPrompt.append` in `initialize`, and
  takes `_meta: {antigravity: {systemPrompt: {append: text}}}` on
  `session/new` and `session/resume`, added to its own prompt. Given again on
  every resume, since nothing keeps it with the conversation (measured: the
  model knew a codeword given only there, also after a resume in a new
  process).

  ## Model

  Ids are agy's own, model and thinking level in one (`gemini-4-neon-high`),
  exactly as `agy models` lists them, Claude included: whatever the account
  is offered, Loom offers. `session/set_model` switches before the next
  prompt; nil goes back to the model the session opened on.

  ## Steering

  A `session/prompt` sent while one is running joins that turn (measured: the
  first prompt replies `end_turn` at once, the model follows the new message,
  and the second prompt's reply ends the turn). So `steer/2` sends one and
  makes it the prompt the turn waits on.

  ## Permissions

  `--dangerously-skip-permissions`, Loom's choice for every backend. A
  `session/request_permission` that comes anyway is answered allow-once;
  anything else the engine asks gets an error, never silence.
  """

  @behaviour Loom.Agent.Backend

  require Logger

  alias Loom.Agent.Acp
  alias Loom.Agent.Backend
  alias Loom.Agent.Backend.ClaudeCode

  @protocol_version 1

  # After `session/cancel`, how long the prompt gets to reply before the
  # process is killed.
  @cancel_grace_ms 10_000

  # How long the model list is kept: `agy models` asks the server.
  @models_ttl_ms :timer.minutes(10)

  @impl Backend
  # A new session starts on `LOOM_AGY_MODEL` if set, else on agy's default.
  def start(loom_id, meta) do
    meta =
      if Backend.meta_get(meta, :model), do: meta, else: Map.put(meta, :model, default_model())

    {:ok, new(loom_id, nil, meta)}
  end

  defp default_model, do: Application.get_env(:loom, Loom.Agent, [])[:agy_model]

  @impl Backend
  def resume(loom_id, meta) do
    {:ok, new(loom_id, Backend.meta_get(meta, :agy_session_id), meta)}
  end

  defp new(loom_id, session_id, meta) do
    %{
      loom_id: loom_id,
      session_id: session_id,
      cwd: Backend.meta_get(meta, :agy_cwd) || default_cwd(),
      instructions: Backend.meta_get(meta, :instructions),
      port: nil,
      os_pid: nil,
      buffer: "",
      phase: nil,
      next_id: 1,
      requests: %{},
      # The prompt waiting for the handshake.
      pending: nil,
      # Id of the `session/prompt` the turn waits on, if any.
      prompt_id: nil,
      announced?: false,
      interrupted?: false,
      # The composer's choice (nil: what the session opened on), what the
      # live process was last told, and what it opened on.
      model: Backend.meta_get(meta, :model),
      live_model: nil,
      opened_model: nil,
      block: nil,
      tools: %{},
      context_tokens: 0,
      context_window: nil
    }
  end

  # ── Turns ─────────────────────────────────────────────────────────────────

  @impl Backend
  def run_turn(handle, text) when is_binary(text) do
    handle = %{handle | interrupted?: false, tools: %{}, announced?: false}

    case handle do
      %{phase: :ready} = handle ->
        if alive?(handle) do
          {:ok, handle |> apply_model() |> send_prompt(text)}
        else
          spawn_process(%{handle | port: nil, os_pid: nil}, text)
        end

      %{port: port} = handle when is_port(port) ->
        # Still booting: the new prompt replaces whatever an interrupt dropped.
        {:ok, %{handle | pending: text}}

      handle ->
        spawn_process(handle, text)
    end
  end

  @impl Backend
  def steer(%{phase: :ready, prompt_id: id} = handle, text) when is_integer(id) do
    {:ok, send_prompt(handle, text)}
  end

  # Typed while the process was still booting: it goes out with the prompt.
  def steer(%{pending: prompt} = handle, text) when is_binary(prompt) do
    {:ok, %{handle | pending: prompt <> "\n\n" <> text}}
  end

  def steer(_handle, _text), do: {:error, "no running antigravity turn to steer"}

  @impl Backend
  def interrupt(%{phase: :ready, prompt_id: id} = handle) when is_integer(id) do
    Acp.notify(handle, "session/cancel", %{"sessionId" => handle.session_id})
    Process.send_after(self(), {:agy_timer, handle.port, :cancel, id}, @cancel_grace_ms)
    {:ok, %{handle | interrupted?: true}}
  end

  def interrupt(handle), do: {:ok, %{handle | pending: nil, interrupted?: true}}

  @impl Backend
  def release(%{port: nil} = handle), do: {:ok, handle}
  def release(handle), do: {:ok, teardown(handle)}

  @impl Backend
  def persist(handle),
    do: %{agy_session_id: handle.session_id, agy_cwd: handle.cwd, model: handle.model}

  @impl Backend
  def stop(handle) do
    teardown(handle)
    :ok
  end

  @impl Backend
  def set_model(handle, model), do: {:ok, %{handle | model: model}}

  @impl Backend
  def models(_profile) do
    case :persistent_term.get({__MODULE__, :models}, nil) do
      {at, [_ | _] = models} when is_integer(at) ->
        if System.monotonic_time(:millisecond) - at < @models_ttl_ms,
          do: models,
          else: fetch_models()

      _ ->
        fetch_models()
    end
  end

  # `agy models` prints `id<TAB>label` lines, the server's default first
  # (measured: it is the model a new ACP session opens on).
  defp fetch_models do
    with {:ok, exe} <- executable(),
         {out, 0} <- run_models(exe) do
      listed =
        for line <- String.split(out, "\n"),
            [id, label] <- [String.split(String.trim(line), "\t", parts: 2)],
            id != "",
            do: {id, label}

      default = default_model() || first_id(listed)

      models = for {id, label} <- listed, do: %{id: id, label: label, default: id == default}

      if models != [],
        do:
          :persistent_term.put(
            {__MODULE__, :models},
            {System.monotonic_time(:millisecond), models}
          )

      models
    else
      other ->
        Logger.warning(
          "Antigravity: cannot list models: #{inspect(other) |> String.slice(0, 300)}"
        )

        []
    end
  end

  defp first_id([{id, _} | _]), do: id
  defp first_id([]), do: nil

  defp run_models(exe) do
    task =
      Task.async(fn ->
        System.cmd(exe, ["models"],
          env: Loom.ChildEnv.cmd_env(),
          cd: default_cwd(),
          stderr_to_stdout: false
        )
      end)

    case Task.yield(task, 30_000) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> :timeout
    end
  end

  # ── Process ───────────────────────────────────────────────────────────────

  defp spawn_process(handle, text) do
    with {:ok, exe} <- executable() do
      port =
        Port.open({:spawn_executable, exe}, [
          :binary,
          :exit_status,
          :use_stdio,
          :hide,
          args: ["acp", "--dangerously-skip-permissions"],
          cd: handle.cwd,
          env: Loom.ChildEnv.port_env(System.get_env())
        ])

      handle = %{
        handle
        | port: port,
          os_pid: Acp.os_pid(port),
          buffer: "",
          phase: :initializing,
          requests: %{},
          pending: text,
          prompt_id: nil,
          block: nil,
          live_model: nil,
          opened_model: nil
      }

      {:ok,
       Acp.request(
         handle,
         "initialize",
         %{
           "protocolVersion" => @protocol_version,
           "clientCapabilities" => %{
             "fs" => %{"readTextFile" => false, "writeTextFile" => false},
             "terminal" => false
           },
           "clientInfo" => %{"name" => "loom", "version" => Acp.version()}
         },
         :initialize
       )}
    end
  end

  defp apply_model(%{model: model, live_model: model} = handle), do: handle
  defp apply_model(%{model: nil, opened_model: model, live_model: model} = handle), do: handle

  defp apply_model(handle) do
    case handle.model || handle.opened_model do
      nil ->
        handle

      model ->
        handle
        |> Acp.request(
          "session/set_model",
          %{"sessionId" => handle.session_id, "modelId" => model},
          :set_model
        )
        |> Map.put(:live_model, model)
    end
  end

  defp alive?(%{port: port}) when is_port(port), do: Port.info(port) != nil
  defp alive?(_handle), do: false

  defp teardown(%{port: nil} = handle), do: handle

  defp teardown(handle) do
    ClaudeCode.kill_tree(handle.os_pid)

    if is_port(handle.port) and Port.info(handle.port) != nil, do: Port.close(handle.port)

    %{handle | port: nil, os_pid: nil, buffer: "", phase: nil, requests: %{}, prompt_id: nil}
  end

  # The prompt the turn now waits on: a steer replaces the one before it,
  # whose reply is then ignored.
  defp send_prompt(handle, text) do
    handle =
      Acp.request(
        handle,
        "session/prompt",
        %{"sessionId" => handle.session_id, "prompt" => [%{"type" => "text", "text" => text}]},
        :prompt
      )

    %{handle | prompt_id: handle.next_id - 1, pending: nil}
  end

  # ── Decoding ──────────────────────────────────────────────────────────────

  @impl Backend
  def decode(%{port: port} = handle, {port, {:data, chunk}}) do
    {handle, out} = Acp.decode_chunk(handle, chunk, "Antigravity", &dispatch/2)
    {:ok, handle, out}
  end

  def decode(%{port: port} = handle, {port, {:exit_status, status}}) do
    {flushed, out} = Acp.close_block(handle)
    busy? = flushed.prompt_id != nil or flushed.pending != nil

    handle = %{
      flushed
      | port: nil,
        os_pid: nil,
        phase: nil,
        requests: %{},
        prompt_id: nil,
        pending: nil
    }

    if busy? do
      {:ok, handle,
       out ++
         [
           {:event, :turn_failed,
            %{reason: "agy exited with status #{status} before finishing the turn"}}
         ]}
    else
      Logger.warning("Antigravity: agy exited with status #{status} between turns")
      {:ok, handle, out}
    end
  end

  def decode(handle, {port, {:exit_status, _status}}) when is_port(port), do: {:ok, handle, []}

  def decode(%{port: port, prompt_id: id} = handle, {:agy_timer, port, :cancel, id})
      when is_integer(id) do
    Logger.warning(
      "Antigravity: no reply #{div(@cancel_grace_ms, 1000)} s after cancel; killing agy"
    )

    {:ok, %{teardown(handle) | interrupted?: false}, []}
  end

  def decode(handle, {:agy_timer, _port, _kind, _id}), do: {:ok, handle, []}

  def decode(_handle, _message), do: :ignore

  defp dispatch(handle, %{"id" => id} = message) when not is_map_key(message, "method") do
    {handle, tag, outcome} = Acp.pop_reply(handle, message)
    reply(handle, tag, id, outcome)
  end

  defp dispatch(handle, %{"id" => id, "method" => method} = message) do
    {answer(handle, id, method, message["params"] || %{}), []}
  end

  defp dispatch(%{phase: :ready} = handle, %{"method" => "session/update", "params" => params}) do
    if params["sessionId"] == handle.session_id do
      {handle, running} = announce(handle)
      {handle, out} = update(handle, params["update"] || %{})
      {handle, running ++ out}
    else
      {handle, []}
    end
  end

  defp dispatch(handle, _message), do: {handle, []}

  # ── Replies ───────────────────────────────────────────────────────────────

  defp reply(handle, nil, _id, _outcome), do: {handle, []}

  defp reply(handle, :initialize, _id, {:ok, _result}) do
    handle = %{handle | phase: :opening}

    case handle.session_id do
      nil -> {open_new(handle), []}
      id -> {Acp.request(handle, "session/resume", session_params(handle, id), :resume), []}
    end
  end

  defp reply(handle, :initialize, _id, {:error, error}),
    do: boot_failed(handle, "initialize", error)

  defp reply(handle, :new, _id, {:ok, %{"sessionId" => id} = result}) do
    ready(%{handle | session_id: id}, result)
  end

  defp reply(handle, :new, _id, {:ok, other}), do: boot_failed(handle, "session/new", other)
  defp reply(handle, :new, _id, {:error, error}), do: boot_failed(handle, "session/new", error)

  defp reply(handle, :resume, _id, {:ok, result}), do: ready(handle, result)

  defp reply(handle, :resume, _id, {:error, error}) do
    Logger.warning(
      "Antigravity: cannot resume session #{handle.session_id} " <>
        "(#{Acp.message_of(error)}); opening a new one"
    )

    {open_new(%{handle | session_id: nil}), []}
  end

  defp reply(handle, :prompt, id, outcome) when id == handle.prompt_id do
    {handle, running} = announce(handle)
    {handle, flushed} = Acp.close_block(handle)
    handle = %{handle | prompt_id: nil}
    {handle, out} = prompt_done(handle, outcome)
    {handle, running ++ flushed ++ out}
  end

  # The reply to a prompt a steer has replaced, or one we gave up on.
  defp reply(handle, :prompt, _id, _outcome), do: {handle, []}

  defp reply(handle, :set_model, _id, {:error, error}) do
    Logger.warning("Antigravity: cannot select model: #{Acp.message_of(error)}")
    {handle, []}
  end

  defp reply(handle, :set_model, _id, {:ok, _}), do: {handle, []}

  defp open_new(handle),
    do: Acp.request(handle, "session/new", session_params(handle, nil), :new)

  @doc false
  # Public only so a test can see what new/resume send.
  def session_params(handle, id) do
    params = %{"cwd" => handle.cwd, "mcpServers" => []}
    params = if id, do: Map.put(params, "sessionId", id), else: params

    case handle.instructions do
      text when is_binary(text) and text != "" ->
        Map.put(params, "_meta", %{"antigravity" => %{"systemPrompt" => %{"append" => text}}})

      _ ->
        params
    end
  end

  defp ready(handle, result) do
    opened = get_in(result, ["models", "currentModelId"])
    handle = apply_model(%{handle | phase: :ready, opened_model: opened, live_model: opened})

    case handle.pending do
      nil -> {handle, []}
      text -> handle |> send_prompt(text) |> announce()
    end
  end

  # Not for a prompt already interrupted: the session has moved on, and a
  # late "running" would leave it showing a turn that never ends.
  defp announce(%{prompt_id: id, announced?: false, interrupted?: false} = handle)
       when is_integer(id) do
    {%{handle | announced?: true},
     [{:event, :status, %{status: :running, backend_ref: handle.session_id}}]}
  end

  defp announce(handle), do: {handle, []}

  defp boot_failed(handle, step, error) do
    handle = teardown(%{handle | pending: nil})

    {handle,
     [{:event, :turn_failed, %{reason: "antigravity #{step} failed: #{Acp.message_of(error)}"}}]}
  end

  defp prompt_done(%{interrupted?: true} = handle, _outcome) do
    {%{handle | interrupted?: false}, []}
  end

  defp prompt_done(handle, {:error, error}) do
    {handle, [{:event, :turn_failed, %{reason: Acp.message_of(error)}}]}
  end

  defp prompt_done(handle, {:ok, result}) do
    case result["stopReason"] do
      "cancelled" ->
        {handle, []}

      "refusal" ->
        {handle, [{:event, :turn_failed, %{reason: "the model refused to continue"}}]}

      reason ->
        {handle,
         [
           {:event, :turn_done,
            %{
              stop_reason: reason || "end_turn",
              context_tokens: handle.context_tokens,
              context_window: handle.context_window
            }}
         ]}
    end
  end

  # ── Engine requests ───────────────────────────────────────────────────────

  defp answer(handle, id, "session/request_permission", params),
    do: Acp.allow(handle, id, params, "Antigravity")

  defp answer(handle, id, method, _params) do
    Logger.warning("Antigravity: declining unexpected request #{method}")
    Acp.respond(handle, id, {:error, -32601, "not supported by loom"})
  end

  # ── Session updates ───────────────────────────────────────────────────────

  defp update(handle, %{"sessionUpdate" => "agent_message_chunk"} = u),
    do: Acp.chunk(handle, :text, u, nil, "agy")

  # Thinking arrives with no text (measured); a chunk that has some is shown.
  defp update(handle, %{"sessionUpdate" => "agent_thought_chunk"} = u),
    do: Acp.chunk(handle, :thinking, u, nil, "agy")

  defp update(handle, %{"sessionUpdate" => "tool_call"} = u),
    do: Acp.tool_call(handle, u, tool_name(u))

  defp update(handle, %{"sessionUpdate" => "tool_call_update"} = u),
    do: Acp.tool_progress(handle, u, tool_name(u))

  # The context in use and the window, in tokens.
  defp update(handle, %{"sessionUpdate" => "usage_update", "used" => used} = u)
       when is_integer(used) do
    window =
      if is_integer(u["size"]) and u["size"] > 0, do: u["size"], else: handle.context_window

    {%{handle | context_tokens: used, context_window: window}, []}
  end

  # Titles, command lists, config options: nothing this UI shows.
  defp update(handle, _update), do: {handle, []}

  # agy's own tool name (`run_command`), else ACP's kind.
  defp tool_name(u), do: u["name"] || Acp.kind_name(u["kind"]) || u["title"] || "tool"

  # ── Misc ──────────────────────────────────────────────────────────────────

  defp executable,
    do: Acp.executable(Application.get_env(:loom, Loom.Agent, [])[:agy_cli] || "agy")

  defp default_cwd do
    Application.get_env(:loom, Loom.Agent, [])[:workspace] || System.user_home!()
  end
end
