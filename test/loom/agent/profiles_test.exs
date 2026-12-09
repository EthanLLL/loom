defmodule Loom.Agent.ProfilesTest do
  # Swaps the application's home and CLI, which every session reads.
  use ExUnit.Case, async: false

  alias Loom.Agent.Backend.ClaudeCode
  alias Loom.Agent.Backend.Codex
  alias Loom.Agent.Profiles

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    home = Application.get_env(:loom, :home)
    agent = Application.get_env(:loom, Loom.Agent, [])

    # A stand-in CLI that records its arguments, one per line, and its stdin.
    cli = Path.join(dir, "claude")

    File.write!(
      cli,
      "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"#{dir}/args\"\ncat > \"#{dir}/stdin.$$\"\n"
    )

    File.chmod!(cli, 0o755)

    Application.put_env(:loom, :home, dir)

    Application.put_env(
      :loom,
      Loom.Agent,
      Keyword.put(agent, :claude_cli, cli)
    )

    on_exit(fn ->
      if home,
        do: Application.put_env(:loom, :home, home),
        else: Application.delete_env(:loom, :home)

      Application.put_env(:loom, Loom.Agent, agent)
    end)

    :ok
  end

  defp args(dir) do
    file = Path.join(dir, "args")
    Enum.find(1..100, fn _ -> File.exists?(file) or (Process.sleep(20) && false) end)
    file |> File.read!() |> String.split("\n", trim: true)
  end

  # Every stdin the stand-in has been given, one file per process.
  defp stdins(dir, lines) do
    read = fn ->
      Path.wildcard(Path.join(dir, "stdin.*"))
      |> Enum.map(&(&1 |> File.read!() |> String.split("\n", trim: true)))
    end

    Enum.find_value(1..100, fn _ ->
      got = read.()
      if got |> List.flatten() |> length() >= lines, do: got, else: Process.sleep(20) && nil
    end) || read.()
  end

  defp put(dir, backend, name, body) do
    File.mkdir_p!(Path.join([dir, "profiles", backend]))
    file = Path.join([dir, "profiles", backend, name])
    File.write!(file, body)
    file
  end

  test "lists the json files under each backend's directory, ignoring odd names",
       %{tmp_dir: dir} do
    assert Profiles.list() == []

    for f <- ["zeta.json", "family-key.json", ".hidden.json", "notes.txt"],
        do: put(dir, "claude_code", f, "{}")

    put(dir, "codex", "relay.json", "{}")
    # Neither a backend's directory nor a profile.
    File.write!(Path.join([dir, "profiles", "loose.json"]), "{}")

    assert Profiles.list() == [
             %{name: "family-key", backend: :claude_code},
             %{name: "zeta", backend: :claude_code},
             %{name: "relay", backend: :codex}
           ]

    assert {:error, _} = Profiles.path(:claude_code, "../etc/passwd")
    assert {:error, _} = Profiles.path(:codex, "zeta")
    assert {:error, _} = Profiles.path(:kiro, "zeta")
  end

  test "a Codex profile needs a URL, a key and its models", %{tmp_dir: dir} do
    put(
      dir,
      "codex",
      "ok.json",
      ~s({"base_url":"https://r.example/v1","api_key":"k","models":["a","b"]})
    )

    put(dir, "codex", "bare.json", ~s({"base_url":"https://r.example/v1","api_key":"k"}))
    put(dir, "codex", "junk.json", "not json")

    assert {:ok, %{base_url: "https://r.example/v1", models: ["a", "b"], headers: %{}}} =
             Profiles.codex("ok")

    assert {:error, "profile bare needs" <> _} = Profiles.codex("bare")
    assert {:error, "profile junk needs" <> _} = Profiles.codex("junk")
    assert {:error, "profile gone not found" <> _} = Profiles.codex("gone")

    assert [%{id: "a", default: true}, %{id: "b", default: false}] = Codex.models("ok")
    assert Codex.models("gone") == []
  end

  test "a Codex session on a missing profile fails by name before asking the server" do
    assert {:error, reason} = Codex.start("a_1", %{codex_profile: "gone"})
    assert reason =~ "profile gone not found"
  end

  test "a session on a profile spawns with --settings", %{tmp_dir: dir} do
    file = put(dir, "claude_code", "fam.json", ~s({"env":{}}))

    {:ok, handle} = ClaudeCode.start("a_1", %{cc_profile: "fam", cc_cwd: dir})
    assert ClaudeCode.persist(handle).cc_profile == "fam"
    {:ok, handle} = ClaudeCode.run_turn(handle, "hi")

    argv = args(dir)
    assert ["--settings", ^file] = Enum.drop_while(argv, &(&1 != "--settings")) |> Enum.take(2)
    ClaudeCode.stop(handle)
  end

  test "the default takes no --settings, --model or --fallback-model", %{tmp_dir: dir} do
    {:ok, handle} = ClaudeCode.start("a_1", %{cc_cwd: dir})
    {:ok, handle} = ClaudeCode.run_turn(handle, "hi")

    argv = args(dir)
    refute "--settings" in argv
    refute "--model" in argv
    refute "--fallback-model" in argv
    ClaudeCode.stop(handle)
  end

  test "a chosen model is spawned with, and persisted", %{tmp_dir: dir} do
    {:ok, handle} = ClaudeCode.start("a_1", %{cc_cwd: dir, model: "haiku"})
    {:ok, handle} = ClaudeCode.run_turn(handle, "hi")

    assert ["--model", "haiku"] = Enum.drop_while(args(dir), &(&1 != "--model")) |> Enum.take(2)
    assert ClaudeCode.persist(handle).model == "haiku"
    ClaudeCode.stop(handle)
  end

  test "a model picked mid-session reaches the live process before the next message",
       %{tmp_dir: dir} do
    {:ok, handle} = ClaudeCode.start("a_1", %{cc_cwd: dir})
    {:ok, handle} = ClaudeCode.run_turn(handle, "hi")
    {:ok, handle} = ClaudeCode.set_model(handle, "sonnet")
    {:ok, handle} = ClaudeCode.run_turn(handle, "again")
    # Unchanged: nothing more to say on the turn after.
    {:ok, handle} = ClaudeCode.run_turn(handle, "and again")

    assert [lines] = stdins(dir, 4)
    assert [hi, control, again, again2] = Enum.map(lines, &Jason.decode!/1)
    assert hi["message"]["content"] == "hi"
    assert control["request"] == %{"subtype" => "set_model", "model" => "sonnet"}
    assert again["message"]["content"] == "again"
    assert again2["message"]["content"] == "and again"
    ClaudeCode.stop(handle)
  end

  test "Claude Code's models are what the CLI answers to initialize, on the profile's settings",
       %{tmp_dir: dir} do
    put(dir, "claude_code", "relay.json", ~s({"env": {}}))

    # Answers the first request on stdin, then waits for stdin to close.
    reply =
      ~s({"type":"control_response","response":{"subtype":"success","request_id":"models",) <>
        ~s("response":{"models":[{"value":"default","displayName":"Default"},) <>
        ~s({"value":"opus","displayName":"Opus 5.5"}]}}})

    cli = Path.join(dir, "claude-models")

    File.write!(cli, """
    #!/bin/sh
    printf '%s\\n' "$@" >> "#{dir}/args"
    read -r line
    printf '%s\\n' "$line" > "#{dir}/stdin.$$"
    echo '{"type":"system","subtype":"status"}'
    echo '#{reply}'
    cat > /dev/null
    """)

    File.chmod!(cli, 0o755)
    agent = Application.get_env(:loom, Loom.Agent)
    Application.put_env(:loom, Loom.Agent, Keyword.put(agent, :claude_cli, cli))

    assert ClaudeCode.models("relay") == [
             %{id: "default", label: "Default", default: true},
             %{id: "opus", label: "Opus 5.5", default: false}
           ]

    assert ["--settings", file] =
             Enum.drop_while(args(dir), &(&1 != "--settings")) |> Enum.take(2)

    assert file == Path.join([dir, "profiles", "claude_code", "relay.json"])

    assert [[request]] = stdins(dir, 1)
    assert %{"request" => %{"subtype" => "initialize"}} = Jason.decode!(request)
  end

  test "a profile that has gone missing fails the turn by name", %{tmp_dir: dir} do
    {:ok, handle} = ClaudeCode.start("a_1", %{cc_profile: "gone", cc_cwd: dir})
    assert {:error, reason} = ClaudeCode.run_turn(handle, "hi")
    assert reason =~ "gone"
  end
end
