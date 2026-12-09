defmodule Loom.Agent.Backend.AntigravityTest do
  @moduledoc """
  The Antigravity adapter against shapes captured from `agy acp` 1.5.21,
  trimmed to the fields it reads. `port` is an atom, so writes are swallowed
  and decoding stays a pure function.
  """
  use ExUnit.Case, async: true

  alias Loom.Agent.Backend
  alias Loom.Agent.Backend.Antigravity

  @sid "3b03c136-e8b3-423a-9ecd-65580dbe79fb"

  defp ready(overrides \\ %{}) do
    {:ok, handle} = Antigravity.resume("a_test", %{agy_session_id: @sid})

    handle
    |> Map.merge(%{
      port: :fake_port,
      phase: :ready,
      prompt_id: 7,
      announced?: true,
      requests: %{7 => :prompt},
      next_id: 8
    })
    |> Map.merge(overrides)
  end

  defp booting(phase, overrides \\ %{}) do
    {:ok, handle} = Antigravity.resume("a_test", %{agy_session_id: @sid, instructions: "LOOM"})
    Map.merge(handle, Map.merge(%{port: :fake_port, phase: phase, pending: "hi"}, overrides))
  end

  defp feed(handle, messages) do
    chunk = Enum.map_join(List.wrap(messages), "", &(Jason.encode!(&1) <> "\n"))
    {:ok, handle, out} = Antigravity.decode(handle, {:fake_port, {:data, chunk}})
    {handle, out}
  end

  # Content events as `{kind, payload}`; the turn's `:started` and `:ended` as they come.
  defp events(out) do
    for item <- out, not match?({:delta, _}, item) do
      case item do
        {:event, kind, payload} -> {kind, payload}
        lifecycle -> lifecycle
      end
    end
  end

  defp update(update, sid \\ @sid) do
    %{
      "jsonrpc" => "2.0",
      "method" => "session/update",
      "params" => %{"sessionId" => sid, "update" => update}
    }
  end

  defp message_chunk(text),
    do:
      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "content" => %{"type" => "text", "text" => text}
      })

  defp reply(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  @tool_input %{"CommandLine" => "uname -m", "toolSummary" => "Check architecture"}

  defp tool(kind, status, extra \\ %{}) do
    update(
      Map.merge(
        %{
          "sessionUpdate" => kind,
          "toolCallId" => "call_1",
          "name" => "run_command",
          "args" => @tool_input,
          "status" => status,
          "kind" => "execute",
          "title" => "uname -m",
          "rawInput" => @tool_input
        },
        extra
      )
    )
  end

  defp opened(model \\ "gemini-4-neon-high"),
    do: %{"sessionId" => @sid, "models" => %{"currentModelId" => model}}

  describe "naming" do
    test "parses, labels and resolves" do
      assert Backend.parse("antigravity") == {:ok, :antigravity}
      assert Backend.parse(:antigravity) == {:ok, :antigravity}
      assert Backend.label(:antigravity) == "Antigravity"
      assert Backend.impl(:antigravity) == Antigravity
    end

    test "persists the conversation, directory and model" do
      handle = ready(%{model: "claude-opus-5-5-high"})

      assert Antigravity.persist(handle) == %{
               agy_session_id: @sid,
               agy_cwd: handle.cwd,
               model: "claude-opus-5-5-high"
             }
    end

    test "resumes from a header read back with string keys" do
      {:ok, handle} =
        Antigravity.resume("a_test", %{"agy_session_id" => @sid, "agy_cwd" => "/srv"})

      assert {handle.session_id, handle.cwd} == {@sid, "/srv"}
    end
  end

  describe "instructions" do
    test "go with new and resume as an appended system prompt" do
      handle = ready(%{instructions: "LOOM"})
      meta = %{"antigravity" => %{"systemPrompt" => %{"append" => "LOOM"}}}

      assert Antigravity.session_params(handle, nil) ==
               %{"cwd" => handle.cwd, "mcpServers" => [], "_meta" => meta}

      assert Antigravity.session_params(handle, @sid)["sessionId"] == @sid
      assert Antigravity.session_params(handle, @sid)["_meta"] == meta
    end

    test "none, none sent" do
      refute Map.has_key?(Antigravity.session_params(ready(), nil), "_meta")
    end
  end

  describe "handshake" do
    test "a resumed session sends the waiting prompt; the engine's first word starts the turn" do
      handle = booting(:opening, %{requests: %{2 => :resume}, next_id: 3})
      {handle, out} = feed(handle, reply(2, opened()))

      assert handle.phase == :ready
      assert handle.prompt_id == 3
      assert handle.pending == nil
      assert events(out) == []

      {handle, out} = feed(handle, message_chunk("hi"))
      assert [{:started, %{backend_ref: @sid}}] = events(out)
      {_handle, out} = feed(handle, message_chunk(" there"))
      assert events(out) == []
    end

    test "the prompt's reply is an end, never a start" do
      {_handle, out} = feed(ready(%{announced?: false}), reply(7, %{"stopReason" => "end_turn"}))
      assert [{:ended, :completed, _}] = events(out)
    end

    test "a resume that fails opens a new conversation" do
      handle = booting(:opening, %{requests: %{2 => :resume}, next_id: 3})

      {handle, []} =
        feed(handle, %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "error" => %{"code" => -32603, "message" => "conversation not found"}
        })

      assert handle.session_id == nil
      assert handle.requests == %{3 => :new}
      {handle, _out} = feed(handle, reply(3, Map.put(opened(), "sessionId", "fresh")))
      assert handle.session_id == "fresh"
    end

    test "a failed session/new fails the turn" do
      handle = booting(:opening, %{session_id: nil, requests: %{2 => :new}})

      {_handle, out} =
        feed(handle, %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "error" => %{"code" => -32000, "message" => "Authentication required"}
        })

      assert [
               {:ended, :failed,
                %{reason: "antigravity session/new failed: Authentication required"}}
             ] =
               events(out)
    end

    test "frames before the session is open are not live" do
      handle = booting(:opening, %{requests: %{2 => :resume}})
      assert {_handle, []} = feed(handle, message_chunk("from the past"))
    end
  end

  describe "model" do
    test "a picked model is set once the session opens, and only when it changed" do
      handle =
        booting(:opening, %{model: "claude-sonnet-5-5-low", requests: %{2 => :resume}, next_id: 3})

      {handle, _} = feed(handle, reply(2, opened()))
      assert handle.requests[3] == :set_model
      assert handle.prompt_id == 4
      assert handle.live_model == "claude-sonnet-5-5-low"

      handle = %{handle | prompt_id: nil, requests: %{}}
      {:ok, same} = Antigravity.set_model(handle, "claude-sonnet-5-5-low")
      assert same.model == "claude-sonnet-5-5-low"
    end

    test "back to the default is the model the session opened on" do
      handle = booting(:opening, %{model: nil, requests: %{2 => :resume}, next_id: 3})
      {handle, _} = feed(handle, reply(2, opened("gemini-4-neon-high")))
      # Nothing picked: no set_model, the prompt goes straight out.
      assert handle.requests == %{3 => :prompt}
      assert handle.opened_model == "gemini-4-neon-high"
    end

    @tag :tmp_dir
    test "the list is agy's, in its order, with LOOM_AGY_MODEL moved first", %{tmp_dir: dir} do
      previous = Application.get_env(:loom, Loom.Agent, [])
      on_exit(fn -> Application.put_env(:loom, Loom.Agent, previous) end)

      cli = Path.join(dir, "agy")
      File.write!(cli, "#!/bin/sh\nprintf 'neon\\tNeon\\ncarbon\\tCarbon\\n'\n")
      File.chmod!(cli, 0o755)
      Application.put_env(:loom, Loom.Agent, Keyword.put(previous, :agy_cli, cli))

      assert [%{id: "neon"}, %{id: "carbon"}] = Antigravity.models(nil)

      Application.put_env(
        :loom,
        Loom.Agent,
        previous |> Keyword.put(:agy_cli, cli) |> Keyword.put(:agy_model, "carbon")
      )

      assert [%{id: "carbon", label: "Carbon"}, %{id: "neon"}] = Antigravity.models(nil)
      # The session, not the backend, names the model a new one starts on.
      assert {:ok, %{model: nil}} = Antigravity.start("a_x", %{})
      assert {:ok, %{model: "neon"}} = Antigravity.start("a_x", %{model: "neon"})
    end
  end

  describe "streaming" do
    test "text is one block until a tool call closes it" do
      {handle, out} = feed(ready(), [message_chunk("The codeword"), message_chunk(" is X.")])
      assert [{:delta, %{type: :block_start, block_type: :text, block_id: "agy." <> _}} | _] = out
      assert events(out) == []

      {_handle, out} = feed(handle, tool("tool_call", "in_progress"))

      assert [
               {:assistant_text, %{text: "The codeword is X."}},
               {:tool_use,
                %{
                  id: "call_1",
                  name: "run_command",
                  input: %{"CommandLine" => "uname -m", "description" => "uname -m"}
                }}
             ] = events(out)
    end

    test "a tool's result comes with its completion" do
      {handle, _} = feed(ready(), tool("tool_call", "in_progress"))
      {handle, []} = feed(handle, tool("tool_call_update", "pending"))

      {_handle, out} =
        feed(
          handle,
          tool("tool_call_update", "completed", %{
            "rawOutput" => %{"output" => "Command output:\naarch64\r\n", "exit_code" => 0}
          })
        )

      assert [{:tool_result, %{id: "call_1", name: "run_command", status: :ok, output: output}}] =
               events(out)

      assert output =~ "aarch64"
    end

    test "thinking with no text shows nothing" do
      {handle, out} = feed(ready(), update(%{"sessionUpdate" => "agent_thought_chunk"}))
      assert out == []
      assert handle.block == nil
    end

    test "usage is the context and the window" do
      {handle, []} =
        feed(
          ready(),
          update(%{"sessionUpdate" => "usage_update", "used" => 9512, "size" => 1_048_576})
        )

      {_handle, out} = feed(handle, reply(7, %{"stopReason" => "end_turn"}))

      assert [
               {:ended, :completed,
                %{stop_reason: "end_turn", context_tokens: 9512, context_window: 1_048_576}}
             ] =
               events(out)
    end

    test "another session's updates are not ours" do
      assert {_handle, []} =
               feed(ready(), update(message_chunk("x")["params"]["update"], "other"))
    end

    test "other ports' messages are ignored" do
      assert Antigravity.decode(ready(), {:other_port, {:data, "{}\n"}}) == :ignore
    end
  end

  describe "steering" do
    test "a steer is a prompt that takes over the turn; the one it replaced ends nothing" do
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
      on_exit(fn -> if Port.info(port), do: Port.close(port) end)

      {:ok, handle} = Antigravity.steer(ready(%{port: port}), "stop at 5", 7)
      assert handle.prompt_id == 8
      assert handle.announced?
      handle = %{handle | port: :fake_port}

      {handle, out} = feed(handle, reply(7, %{"stopReason" => "end_turn"}))
      assert out == []
      assert handle.prompt_id == 8

      {_handle, out} = feed(handle, reply(8, %{"stopReason" => "end_turn"}))
      assert [{:ended, :completed, _}] = events(out)
    end

    test "typed while booting, it goes out with the prompt" do
      assert {:ok, %{pending: "hi\n\nand this"}} =
               Antigravity.steer(booting(:initializing), "and this", 7)
    end

    test "with no turn there is nothing to steer" do
      assert {:error, _} = Antigravity.steer(ready(%{prompt_id: nil}), "late", 7)
    end
  end

  describe "turn end" do
    test "a cancelled prompt ends the turn interrupted" do
      {:ok, handle} = Antigravity.interrupt(ready())
      {handle, out} = feed(handle, reply(7, %{"stopReason" => "cancelled"}))
      assert [{:ended, :interrupted, %{}}] = events(out)
      assert handle.prompt_id == nil
    end

    test "stopped while booting, the prompt is dropped and the adapter says the turn ended" do
      {:ok, handle} = Antigravity.interrupt(booting(:initializing))
      assert handle.pending == nil
      assert_received {:agy_cancelled, _} = message
      assert {:ok, _handle, [{:ended, :interrupted, %{}}]} = Antigravity.decode(handle, message)
    end

    test "an error reply fails the turn with its message" do
      {_handle, out} =
        feed(ready(), %{
          "jsonrpc" => "2.0",
          "id" => 7,
          "error" => %{"code" => -32603, "message" => "quota exhausted"}
        })

      assert [{:ended, :failed, %{reason: "quota exhausted"}}] = events(out)
    end

    test "agy exiting under a turn fails it" do
      {handle, out} =
        case Antigravity.decode(ready(), {:fake_port, {:exit_status, 2}}) do
          {:ok, handle, out} -> {handle, out}
        end

      assert [{:ended, :failed, %{reason: "agy exited with status 2 before finishing the turn"}}] =
               events(out)

      assert handle.port == nil
    end
  end

  describe "engine requests" do
    test "anything but a permission is declined, never left unanswered" do
      # The fake port swallows the answer; what matters is that nothing raises
      # and no event comes of it.
      assert {_handle, []} =
               feed(ready(), %{
                 "jsonrpc" => "2.0",
                 "id" => "1",
                 "method" => "session/request_permission",
                 "params" => %{"options" => [%{"optionId" => "allow", "kind" => "allow_once"}]}
               })

      assert {_handle, []} =
               feed(ready(), %{"jsonrpc" => "2.0", "id" => "2", "method" => "fs/read_text_file"})
    end
  end
end
