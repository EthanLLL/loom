defmodule Loom.ChildEnvTest do
  use ExUnit.Case, async: true

  alias Loom.ChildEnv

  @parent %{
    "HOME" => "/home/u",
    "LANG" => "C.UTF-8",
    "LOOM_PASSWORD" => "secret",
    "SECRET_KEY_BASE" => "kb",
    "PHX_SERVER" => "true",
    "RELEASE_ROOT" => "/srv/rel/loom",
    "RELEASE_COOKIE" => "cookie",
    "PATH" => "/srv/rel/loom/erts-16.3/bin:/srv/rel/loom/bin:/home/u/.local/bin:/usr/bin"
  }

  test "loom's own variables do not reach children" do
    env = ChildEnv.map(@parent)

    for name <- ~w(LOOM_PASSWORD SECRET_KEY_BASE PHX_SERVER RELEASE_ROOT RELEASE_COOKIE) do
      refute Map.has_key?(env, name), "#{name} leaked"
    end

    assert env["HOME"] == "/home/u"
    assert env["LANG"] == "C.UTF-8"
  end

  test "every LOOM_ setting is dropped, however new, but the skills' way to bin/loom" do
    env =
      ChildEnv.map(
        Map.merge(@parent, %{
          "LOOM_TURN_KVS_CHANNEL" => "arn:x",
          "LOOM_APNS_KEY_FILE" => "/k.p8",
          "LOOM_SOMETHING_LATER" => "x",
          "LOOM_ENV_FILE" => "/srv/loom/.env"
        })
      )

    refute Enum.any?(Map.keys(env), &(String.starts_with?(&1, "LOOM_") and &1 != "LOOM_ENV_FILE"))
    assert env["LOOM_ENV_FILE"] == "/srv/loom/.env"
  end

  test "the release's directories come off PATH, the rest stays in order" do
    assert ChildEnv.map(@parent)["PATH"] == "/home/u/.local/bin:/usr/bin"
  end

  test "outside a release PATH is left alone" do
    env = Map.delete(@parent, "RELEASE_ROOT")
    assert ChildEnv.map(env)["PATH"] == @parent["PATH"]
  end

  test "the port form unsets what it drops" do
    env = ChildEnv.port_env(@parent)

    assert {~c"LOOM_PASSWORD", false} in env
    assert {~c"HOME", ~c"/home/u"} in env
  end

  test "a spawned child is killed before loom under memory pressure" do
    if System.find_executable("choom") do
      # Lingers a moment: a port whose process has already exited has no
      # `:os_pid` to ask for, and this one could finish first.
      {exe, args} =
        ChildEnv.command("sh", ["-c", "echo $(cat /proc/self/oom_score_adj) $$; sleep 1"])

      port = Port.open({:spawn_executable, exe}, [:binary, :exit_status, args: args])
      {:os_pid, os_pid} = Port.info(port, :os_pid)

      assert_receive {^port, {:data, out}}
      assert [adj, pid] = String.split(out)
      assert String.to_integer(adj) >= 500
      # choom execs in place, so the port's pid is the child's own
      assert String.to_integer(pid) == os_pid
    else
      assert ChildEnv.command("sh", ["-c", "true"]) == {"sh", ["-c", "true"]}
    end
  end
end
