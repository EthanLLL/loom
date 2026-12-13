defmodule LoomWeb.SignedOutTest do
  @moduledoc """
  Signing a device out must close the bare WebSockets it had open, not only
  its `UserSocket`: they check the token once, as they open.
  """
  use ExUnit.Case, async: true

  alias LoomWeb.DevicePortSocket

  test "a relayed device port closes when its login is signed out" do
    login = "login-#{System.unique_integer([:positive])}"
    # The socket's own process is this one; the device channel is a stand-in.
    channel = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, state} = DevicePortSocket.init({channel, 5900, login})

    LoomWeb.Endpoint.broadcast("login:#{login}", "disconnect", %{})
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"} = message

    assert {:stop, :normal, {1008, "signed out"}, _} =
             DevicePortSocket.handle_info(message, state)
  end

  test "another login's sign-out is not heard" do
    channel = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _state} = DevicePortSocket.init({channel, 5900, "mine"})

    LoomWeb.Endpoint.broadcast("login:theirs", "disconnect", %{})
    refute_receive %Phoenix.Socket.Broadcast{}, 100
  end
end
