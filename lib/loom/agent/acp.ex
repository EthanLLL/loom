defmodule Loom.Agent.Acp do
  @moduledoc """
  The parts of the Agent Client Protocol that the ACP backends (Kiro,
  Antigravity) speak alike: newline-delimited JSON-RPC 2.0 on a port, text
  streamed in chunks with no block id, and tool calls that open a card and
  report progress until they complete or fail.

  Each adapter keeps its own state machine (handshake, steering, what its
  engine's `_meta` means) and calls these on its handle, which carries
  `port`, `next_id`, `requests`, `block` and `tools`.
  """

  require Logger

  alias Loom.Agent.Jsonl

  # ── Wire ──────────────────────────────────────────────────────────────────

  @doc "Send a request; `tag` says what its reply will mean."
  def request(handle, method, params, tag) do
    id = handle.next_id
    write(handle, %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    %{handle | next_id: id + 1, requests: Map.put(handle.requests, id, tag)}
  end

  def notify(handle, method, params) do
    write(handle, %{"jsonrpc" => "2.0", "method" => method, "params" => params})
  end

  @doc "Answer a request from the engine: `{:ok, result}` or `{:error, code, message}`."
  def respond(handle, id, outcome) do
    message =
      case outcome do
        {:ok, result} ->
          %{"jsonrpc" => "2.0", "id" => id, "result" => result}

        {:error, code, msg} ->
          %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => msg}}
      end

    write(handle, message)
  end

  defp write(handle, message) do
    # A CLI that exits at once can close the port before the first write; the
    # `exit_status` on its way says why.
    try do
      Port.command(handle.port, Jsonl.line(message))
    rescue
      ArgumentError -> :closed
    end

    handle
  end

  @doc """
  Feed a chunk of port output through `dispatch.(handle, message)`, line by
  line, keeping a partial line in `handle.buffer`.
  """
  def decode_chunk(handle, chunk, label, dispatch) do
    {lines, buffer} = Jsonl.split(handle.buffer <> chunk)

    Enum.reduce(lines, {%{handle | buffer: buffer}, []}, fn line, {acc, out} ->
      case Jason.decode(line) do
        {:ok, message} ->
          {acc, produced} = dispatch.(acc, message)
          {acc, out ++ produced}

        {:error, _} ->
          Logger.warning("#{label}: unparseable output line: #{String.slice(line, 0, 200)}")
          {acc, out}
      end
    end)
  end

  @doc "Pop the tag of the request a reply answers, and the reply's outcome."
  def pop_reply(handle, %{"id" => id} = message) do
    {tag, requests} = Map.pop(handle.requests, id)

    outcome =
      case message do
        %{"error" => error} when not is_nil(error) -> {:error, error}
        _ -> {:ok, message["result"] || %{}}
      end

    {%{handle | requests: requests}, tag, outcome}
  end

  @doc """
  Approve a `session/request_permission`: allow once, else allow always.
  Must be answered either way, or the turn stalls.
  """
  def allow(handle, id, params, label) do
    options = params["options"] || []

    choice =
      Enum.find(options, &(&1["kind"] == "allow_once")) ||
        Enum.find(options, &(&1["kind"] == "allow_always"))

    case choice do
      %{"optionId" => option} ->
        respond(
          handle,
          id,
          {:ok, %{"outcome" => %{"outcome" => "selected", "optionId" => option}}}
        )

      nil ->
        Logger.warning("#{label}: permission request with no allow option: #{inspect(options)}")
        respond(handle, id, {:ok, %{"outcome" => %{"outcome" => "cancelled"}}})
    end
  end

  # ── Text blocks ───────────────────────────────────────────────────────────

  @doc """
  Append a text or thinking chunk to the open block, opening one first if
  there is none or it is of another kind or `key`. ACP chunks carry no block
  id; ids are `prefix` and random hex, since a counter restarts with the
  process and would reuse ids the transcript already holds.
  """
  def chunk(handle, type, update, key, prefix) do
    text = get_in(update, ["content", "text"])

    if is_binary(text) do
      {handle, closed} =
        case handle.block do
          %{type: ^type, key: ^key} -> {handle, []}
          nil -> {handle, []}
          _other -> close_block(handle)
        end

      {handle, opened} =
        case handle.block do
          nil ->
            id = prefix <> "." <> random_id()

            {%{handle | block: %{id: id, type: type, key: key, text: ""}},
             [{:delta, %{block_id: id, type: :block_start, block_type: type}}]}

          _ ->
            {handle, []}
        end

      block = handle.block

      {%{handle | block: %{block | text: block.text <> text}},
       closed ++ opened ++ [{:delta, %{block_id: block.id, type: type, chunk: text}}]}
    else
      {handle, []}
    end
  end

  def close_block(%{block: nil} = handle), do: {handle, []}

  def close_block(%{block: block} = handle) do
    kind = if block.type == :thinking, do: :thinking, else: :assistant_text

    {%{handle | block: nil},
     [
       {:delta, %{block_id: block.id, type: :block_end}},
       {:event, kind, %{block_id: block.id, text: block.text}}
     ]}
  end

  # ── Tools ─────────────────────────────────────────────────────────────────

  @doc """
  A `tool_call`: closes the open text block and opens the tool's card, or,
  for an id already seen, is progress. `name` is the engine's tool name.
  """
  def tool_call(handle, u, name) do
    {handle, flushed} = close_block(handle)
    id = u["toolCallId"]

    if Map.has_key?(handle.tools, id) do
      {handle, out} = tool_progress(handle, u, name)
      {handle, flushed ++ out}
    else
      handle = %{handle | tools: Map.put(handle.tools, id, name)}

      out = [
        {:delta, %{block_id: id, type: :tool_use_start, name: name, id: id}},
        {:event, :tool_use, %{id: id, block_id: id, name: name, input: tool_input(u)}}
      ]

      {handle, out2} = tool_progress(handle, u, name)
      {handle, flushed ++ out ++ out2}
    end
  end

  @doc "A `tool_call_update`: output so far, or the result once it is done."
  def tool_progress(handle, u, name) do
    id = u["toolCallId"]

    case u["status"] do
      status when status in ["completed", "failed"] ->
        name = Map.get(handle.tools, id) || name

        {%{handle | tools: Map.put(handle.tools, id, name)},
         [
           {:event, :tool_result,
            %{
              id: id,
              name: name,
              status: if(status == "failed", do: :error, else: :ok),
              output: tool_output(u)
            }}
         ]}

      _ ->
        case content_text(u["content"]) do
          "" -> {handle, []}
          text -> {handle, [{:delta, %{block_id: id, type: :tool_output, chunk: text}}]}
        end
    end
  end

  @doc "ACP's tool `kind` as a short name, for engines that give none of their own."
  def kind_name("execute"), do: "shell"
  def kind_name("read"), do: "read"
  def kind_name("edit"), do: "edit"
  def kind_name("delete"), do: "delete"
  def kind_name("move"), do: "move"
  def kind_name("search"), do: "search"
  def kind_name("fetch"), do: "fetch"
  def kind_name(_kind), do: nil

  defp tool_input(u) do
    input = u["rawInput"]

    input =
      if is_map(input), do: Map.drop(input, ["__tool_use_purpose"]), else: %{"input" => input}

    case u["title"] do
      title when is_binary(title) -> Map.put_new(input, "description", title)
      _ -> input
    end
  end

  defp tool_output(u) do
    case content_text(u["content"]) do
      "" -> raw_output(u["rawOutput"])
      text -> text
    end
  end

  defp raw_output(nil), do: ""
  defp raw_output(text) when is_binary(text), do: text
  defp raw_output(%{"message" => message}) when is_binary(message), do: message
  defp raw_output(%{"output" => output}) when is_binary(output), do: output

  defp raw_output(%{"items" => items}) when is_list(items) do
    Enum.map_join(items, "\n", fn
      %{"Json" => %{"stdout" => out} = json} -> out <> (json["stderr"] || "")
      %{"Text" => text} when is_binary(text) -> text
      other -> inspect(other)
    end)
  end

  defp raw_output(other), do: Jason.encode!(other)

  defp content_text(list) when is_list(list) do
    list
    |> Enum.map(fn
      %{"type" => "content", "content" => %{"text" => text}} when is_binary(text) -> text
      %{"type" => "diff", "path" => path} -> "edited #{path}"
      %{"text" => text} when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.join()
  end

  defp content_text(_), do: ""

  # ── Misc ──────────────────────────────────────────────────────────────────

  @doc "A JSON-RPC error as one line for the transcript."
  def message_of(%{"message" => _, "data" => %{"errorType" => type}} = error)
      when is_binary(type) do
    message_of(Map.delete(error, "data")) <> " (#{type})"
  end

  def message_of(%{"message" => message} = error) do
    case error["data"] do
      %{"message" => detail} when is_binary(detail) -> "#{message}: #{detail}"
      detail when is_binary(detail) -> "#{message}: #{detail}"
      _ -> message
    end
  end

  def message_of(other) when is_binary(other), do: other
  def message_of(other), do: inspect(other)

  def executable(configured) do
    case System.find_executable(configured) do
      nil -> {:error, "could not find the `#{configured}` executable on PATH"}
      path -> {:ok, path}
    end
  end

  def os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      nil -> nil
    end
  end

  def version, do: Application.spec(:loom, :vsn) |> to_string()

  def random_id, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
end
