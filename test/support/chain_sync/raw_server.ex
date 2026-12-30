defmodule ChainSync.RawServer do
  @moduledoc false
  # A WebSocket server on a plain TCP socket. The test process controls each
  # frame and each socket, so it can end a connection in any way.
  #
  # The test process receives `{:connected, conn}` for each connection and
  # `{:request, conn, map}` for each JSON message from the client.

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  def start_link(test_pid) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    pid = spawn_link(fn -> accept(listener, test_pid) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    {:ok, "ws://localhost:#{port}/"}
  end

  def reply(conn, message), do: :gen_tcp.send(conn, frame(1, Jason.encode!(message)))

  def close_frame(conn), do: :gen_tcp.send(conn, frame(8, <<1001::16, "going away">>))

  def close(conn), do: :gen_tcp.close(conn)

  # Sends only the first part of a frame, then closes the socket.
  def close_in_frame(conn) do
    <<part::binary-size(300), _rest::binary>> = frame(1, String.duplicate("x", 5_000))
    :ok = :gen_tcp.send(conn, part)
    Process.sleep(50)
    close(conn)
  end

  defp accept(listener, test_pid) do
    {:ok, conn} = :gen_tcp.accept(listener)
    spawn_link(fn -> serve(conn, test_pid) end)
    accept(listener, test_pid)
  end

  defp serve(conn, test_pid) do
    {:ok, request} = :gen_tcp.recv(conn, 0)
    [_, key] = Regex.run(~r/Sec-WebSocket-Key: (\S+)/, request)
    accept = Base.encode64(:crypto.hash(:sha, key <> @guid))

    :ok =
      :gen_tcp.send(conn, [
        "HTTP/1.1 101 Switching Protocols\r\n",
        "Upgrade: websocket\r\nConnection: Upgrade\r\n",
        "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
      ])

    send(test_pid, {:connected, conn})
    read(conn, test_pid, <<>>)
  end

  defp read(conn, test_pid, buffer) do
    case :gen_tcp.recv(conn, 0) do
      {:ok, data} -> read(conn, test_pid, decode(buffer <> data, conn, test_pid))
      {:error, _reason} -> :ok
    end
  end

  # Frames from a client are always masked.
  defp decode(<<1::1, 0::3, op::4, 1::1, 126::7, len::16, rest::binary>>, conn, pid)
       when byte_size(rest) >= len + 4,
       do: decode_payload(op, len, rest, conn, pid)

  defp decode(<<1::1, 0::3, op::4, 1::1, len::7, rest::binary>>, conn, pid)
       when len < 126 and byte_size(rest) >= len + 4,
       do: decode_payload(op, len, rest, conn, pid)

  defp decode(buffer, _conn, _pid), do: buffer

  defp decode_payload(op, len, data, conn, pid) do
    <<mask::binary-size(4), payload::binary-size(len), rest::binary>> = data

    case op do
      1 -> send(pid, {:request, conn, payload |> unmask(mask) |> Jason.decode!()})
      9 -> :gen_tcp.send(conn, frame(10, unmask(payload, mask)))
      _ -> :ok
    end

    decode(rest, conn, pid)
  end

  defp unmask(payload, mask) do
    key = String.duplicate(mask, div(byte_size(payload), 4) + 1)
    :crypto.exor(payload, binary_part(key, 0, byte_size(payload)))
  end

  defp frame(op, payload) when byte_size(payload) < 126,
    do: <<1::1, 0::3, op::4, 0::1, byte_size(payload)::7, payload::binary>>

  defp frame(op, payload),
    do: <<1::1, 0::3, op::4, 0::1, 126::7, byte_size(payload)::16, payload::binary>>
end
