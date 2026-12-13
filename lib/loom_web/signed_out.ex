defmodule LoomWeb.SignedOut do
  @moduledoc """
  Signing a device out (`LoomWeb.AuthController.revoke/2`) broadcasts
  `disconnect` on `login:<id>`. Phoenix drops a `LoomWeb.UserSocket` on it by
  itself (`id/1`); the bare WebSockets (`LoomWeb.VncSocket`,
  `LoomWeb.DevicePortSocket`) check the token only as they open, so they
  subscribe here and close on it too. Without that a signed-out phone that had
  the browser or a Mac's screen open kept seeing and driving it.
  """

  @doc "Follow `login`'s sign-out from the calling process. A token from before logins has none."
  def watch(login) when is_binary(login),
    do: Phoenix.PubSub.subscribe(Loom.PubSub, "login:" <> login)

  def watch(_login), do: :ok

  @doc "The close frame: policy violation, said plainly."
  def close, do: {1008, "signed out"}
end
