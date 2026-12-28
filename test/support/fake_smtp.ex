defmodule PhoenixKitEmails.Test.FakeSmtp do
  @moduledoc """
  A one-session SMTP server on localhost that goes wrong where the test says.

  The script names what happens at a stage: `:rcpt` or `:body` (after the
  final dot). `:drop` closes the connection without answering; a binary is
  sent as the reply. Every other stage is answered as a healthy server would.
  """

  @doc "Starts the server and returns the Swoosh SMTP adapter config for it."
  def start(script) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    spawn(fn ->
      {:ok, socket} = :gen_tcp.accept(listener, 5_000)
      say(socket, "220 fake.test ESMTP\r\n")
      serve(socket, Map.new(script))
      :gen_tcp.close(listener)
    end)

    [relay: "127.0.0.1", port: port, tls: :never, auth: :never, no_mx_lookups: true]
  end

  defp serve(socket, script) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, "EHLO" <> _} -> answer(socket, script, "250 fake.test\r\n")
      {:ok, "MAIL" <> _} -> answer(socket, script, "250 ok\r\n")
      {:ok, "RCPT" <> _} -> stage(socket, script, :rcpt, "250 ok\r\n")
      {:ok, "DATA" <> _} -> body(socket, script)
      _ -> :gen_tcp.close(socket)
    end
  end

  defp body(socket, script) do
    say(socket, "354 go on\r\n")
    read_body(socket)
    stage(socket, script, :body, "250 queued\r\n")
  end

  defp read_body(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, ".\r\n"} -> :ok
      {:ok, _line} -> read_body(socket)
    end
  end

  defp stage(socket, script, name, healthy) do
    case Map.get(script, name, healthy) do
      :drop -> :gen_tcp.close(socket)
      reply -> answer(socket, script, reply)
    end
  end

  defp answer(socket, script, reply) do
    say(socket, reply)
    serve(socket, script)
  end

  defp say(socket, reply), do: :gen_tcp.send(socket, reply)
end
