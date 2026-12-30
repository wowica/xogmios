defmodule Xogmios.ChainSync.Client do
  @moduledoc false
  # Runs `:banana_websocket_client` and makes sure that each loss of the
  # connection goes through the `ondisconnect` callback.
  #
  # Used alone, version 0.0.3 of the library does not recover when:
  #
  #   * the server sends a close frame. The library goes to the `disconnected`
  #     state, does not call `ondisconnect` and stays there.
  #   * the connection closes in the middle of a frame. The library keeps the
  #     partial frame and reads the next handshake as a part of it.
  #   * the socket reports an error, or a send fails. The library stops the
  #     process.
  #
  # `ondisconnect` must return a `:reconnect` or a `:close` tuple. The interval
  # `:infinity` keeps the process alive without a connection. Because of this
  # rule, a change to `disconnected` without a timeout action always means that
  # the library did not call `ondisconnect`.

  @behaviour :gen_statem

  require Record

  @library :banana_websocket_client
  @source "banana_websocket_client/src"

  Record.defrecordp(
    :context,
    Record.extract(:context, from_lib: @source <> "/banana_websocket_client.erl")
  )

  Record.defrecordp(
    :transport,
    Record.extract(:transport, from_lib: @source <> "/websocket_req.hrl")
  )

  @spec start_link(term(), String.t(), module(), Keyword.t(), Keyword.t()) ::
          {:ok, pid()} | {:error, term()}
  def start_link(name, url, handler, handler_args, opts) do
    uri = URI.parse(url)

    with {:ok, protocol, default_port} <- protocol(uri.scheme) do
      path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
      host = String.to_charlist(uri.host || "")
      port = uri.port || default_port

      args = [protocol, host, port, String.to_charlist(path), handler, handler_args, opts]
      :gen_statem.start_link(name, __MODULE__, args, [])
    end
  end

  defp protocol("ws"), do: {:ok, :ws, 80}
  defp protocol("wss"), do: {:ok, :wss, 443}
  defp protocol(scheme), do: {:error, {:unsupported_url_scheme, scheme}}

  @impl true
  def callback_mode, do: :state_functions

  @impl true
  def init(args), do: @library.init(args)

  @impl true
  def terminate(reason, state_name, data), do: @library.terminate(reason, state_name, data)

  @impl true
  def code_change(vsn, state_name, data, extra),
    do: @library.code_change(vsn, state_name, data, extra)

  # A frame that was queued before the connection closed. It has no destination.
  def disconnected(:cast, {:cast_frame, _frame}, _data), do: :keep_state_and_data

  def disconnected(type, event, data) do
    type |> @library.disconnected(event, data) |> handle_result()
  end

  def handshaking(:info, {tag, _socket, reason}, data) when tag in [:tcp_error, :ssl_error],
    do: disconnect({:error, reason}, data)

  def handshaking(:info, :keepalive, data), do: keepalive(:handshaking, data)

  def handshaking(type, event, data) do
    type |> @library.handshaking(event, data) |> handle_result()
  end

  def connected(:info, {tag, _socket}, data) when tag in [:tcp_closed, :ssl_closed],
    do: disconnect({:remote, :closed}, data)

  def connected(:info, {tag, _socket, reason}, data) when tag in [:tcp_error, :ssl_error],
    do: disconnect({:error, reason}, data)

  def connected(:info, :keepalive, data), do: keepalive(:connected, data)

  def connected(type, event, data) do
    case call_library(:connected, type, event, data) do
      {:send_failed, reason} -> disconnect({:error, reason}, data)
      # The library could not send the reply of a callback.
      {:stop, {:error, reason}, data} when is_atom(reason) -> disconnect({:error, reason}, data)
      result -> handle_result(result)
    end
  end

  defp keepalive(state_name, data) do
    case call_library(state_name, :info, :keepalive, data) do
      {:send_failed, reason} -> disconnect({:error, reason}, data)
      result -> handle_result(result)
    end
  end

  # The library asserts that pings, pongs and casts are sent. When the socket is
  # already closed, the assertion raises. Exceptions from `websocket_handle` and
  # `websocket_info` do not get here, because the library catches them.
  defp call_library(state_name, type, event, data) do
    apply(@library, state_name, [type, event, data])
  rescue
    error in [MatchError, CaseClauseError] ->
      case error.term do
        {:error, reason} -> {:send_failed, reason}
        _ -> reraise error, __STACKTRACE__
      end
  end

  # The library did not call `ondisconnect`: the server sent a close frame.
  defp handle_result({:next_state, :disconnected, data}),
    do: disconnect({:remote, :closed}, data)

  defp handle_result({:next_state, :disconnected, data, actions}),
    do: {:next_state, :disconnected, reset(data), actions}

  defp handle_result(result), do: result

  defp disconnect(reason, data) do
    {handler, handler_state} = context(data, :handler)

    case handler.ondisconnect(reason, handler_state) do
      {:reconnect, interval, new_state} ->
        data = data |> context(handler: {handler, new_state}) |> reset()
        {:next_state, :disconnected, data, {{:timeout, :connect}, interval, :connect}}

      {:close, close_reason, new_state} ->
        {:stop, close_reason, context(data, handler: {handler, new_state})}
    end
  end

  # Removes all that belongs to the old connection, so that the next connection
  # starts clean.
  defp reset(data) do
    req = context(data, :wsreq)
    transport(mod: mod, name: name, closed: closed, error: error) = :websocket_req.transport(req)

    with socket when socket != :undefined <- :websocket_req.socket(req), do: mod.close(socket)
    flush_socket(name, closed, error)
    cancel_keepalive(:websocket_req.get(:keepalive_timer, req))

    req =
      :websocket_req.set(
        [
          socket: :undefined,
          keepalive_timer: :undefined,
          key: :wsc_lib.generate_ws_key(),
          remaining: :undefined,
          fin: :undefined,
          opcode: :undefined,
          continuation: :undefined,
          continuation_opcode: :undefined
        ],
        req
      )

    context(data, wsreq: req, buffer: <<>>, ka_attempts: 0)
  end

  defp flush_socket(name, closed, error) do
    receive do
      {^name, _socket, _data} -> flush_socket(name, closed, error)
      {^closed, _socket} -> flush_socket(name, closed, error)
      {^error, _socket, _reason} -> flush_socket(name, closed, error)
    after
      0 -> :ok
    end
  end

  defp cancel_keepalive(:undefined), do: :ok

  defp cancel_keepalive(timer) do
    if Process.cancel_timer(timer) == false do
      receive do
        :keepalive -> :ok
      after
        0 -> :ok
      end
    end

    :ok
  end
end
