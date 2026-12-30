defmodule Xogmios.ChainSync.Connection do
  @moduledoc """
  This module implements a connection with the Ogmios Websocket server
  for the Chain Synchronization protocol.
  """
  require Logger

  alias Xogmios.ChainSync.Cursor
  alias Xogmios.ChainSync.Messages
  alias Xogmios.HealthCheck

  # The key in the state of the client that holds the `Cursor`.
  @cursor :__cursor__

  @doc false
  def put_new_cursor(state), do: Map.put_new(state, @cursor, %Cursor{})

  @doc false
  # On the first connection, starts the sync as set by `sync_from`. After that,
  # continues from the last known points.
  def start_message(state) do
    case Cursor.points(state[@cursor]) do
      [] -> Messages.initial_sync()
      points -> Messages.find_intersection(points)
    end
  end

  @doc false
  def disconnected(state), do: put_cursor(state, %{state[@cursor] | synced?: false})

  @doc false
  # The server found an intersection with the points from the client.
  def handle_intersection(intersection, state) do
    cursor = %{state[@cursor] | synced?: true}
    point = Cursor.to_point(intersection)

    if Cursor.last(cursor) in [nil, point] do
      state = put_cursor(state, Cursor.backward(cursor, point))

      if cursor.next_block?,
        do: {:reply, {:text, Messages.next_block_start()}, state},
        else: {:ok, state}
    else
      # The last known block is not on the chain anymore.
      handle_backward(intersection, put_cursor(state, cursor))
    end
  end

  @doc false
  def handle_backward(raw_point, state) do
    point = Cursor.to_point(raw_point)

    if point != nil and point == Cursor.last(state[@cursor]) do
      # The node confirms the position of the client. There is nothing to undo.
      {:reply, {:text, Messages.next_block()}, state}
    else
      cursor = Cursor.backward(state[@cursor], point)
      raw_point |> state.handler.handle_rollback(state) |> handle_response(cursor)
    end
  end

  @doc false
  def handle_forward(block, state) do
    cursor = Cursor.forward(%{state[@cursor] | synced?: true}, Cursor.to_point(block))
    block |> state.handler.handle_block(state) |> handle_response(cursor)
  end

  @doc false
  # A message to the process can request the next block. While there is no
  # intersection, the request must wait: the sync sends it later.
  def request_next_block(state) do
    cursor = state[@cursor]
    state = put_cursor(state, %{cursor | next_block?: true})

    if cursor.synced?,
      do: {:reply, {:text, Messages.next_block()}, state},
      else: {:ok, state}
  end

  defp handle_response(response, cursor) do
    case response do
      {:ok, :next_block, new_state} ->
        new_state = put_cursor(new_state, %{cursor | next_block?: true})
        {:reply, {:text, Messages.next_block()}, new_state}

      {:ok, new_state} ->
        {:ok, put_cursor(new_state, %{cursor | next_block?: false})}

      {:close, new_state} ->
        {:close, "finished", put_cursor(new_state, cursor)}

      response ->
        Logger.warning("Invalid response #{inspect(response)}")
    end
  end

  defp put_cursor(state, cursor), do: Map.put(state, @cursor, cursor)

  @doc false
  # Handles messages from `Xogmios.ChainSync.call/2`. Stores caller/ref in state
  # and passes only the bare message to the user's handle_info callback.
  def handle_call_message(message, caller, ref, state) do
    state = Map.merge(state, %{caller: caller, caller_ref: ref})

    if function_exported?(state.handler, :handle_info, 2) do
      case state.handler.handle_info(message, state) do
        {:reply, reply, new_state} ->
          send(caller, {ref, {:ok, reply}})
          {:ok, clear_caller(new_state)}

        {:ok, :next_block, new_state} ->
          new_state |> clear_caller() |> request_next_block()

        {:ok, new_state} ->
          {:ok, clear_caller(new_state)}

        {:close, new_state} ->
          {:close, "finished", clear_caller(new_state)}

        response ->
          Logger.warning("Invalid response from handle_info: #{inspect(response)}")
          {:ok, clear_caller(state)}
      end
    else
      Logger.warning("Unhandled info message #{inspect(message)}")
      {:ok, clear_caller(state)}
    end
  end

  defp clear_caller(state), do: %{state | caller: nil, caller_ref: nil}

  defmacro __using__(_opts) do
    quote do
      @behaviour :banana_websocket_client

      require Logger

      @name __MODULE__

      def child_spec(opts) do
        %{
          id: Keyword.get(opts, :id, __MODULE__),
          start: {__MODULE__, :start_link, [opts]},
          shutdown: 5_000,
          restart: Keyword.get(opts, :restart, :temporary),
          type: :worker
        }
      end

      defp send_start_message(state) do
        start_message = Xogmios.ChainSync.Connection.start_message(state)
        :banana_websocket_client.cast(self(), {:text, start_message})
      end

      @impl true
      def init(state) do
        initial_state =
          state
          |> Enum.into(%{})
          |> Map.merge(%{handler: __MODULE__})
          |> Xogmios.ChainSync.Connection.put_new_cursor()

        {:reconnect, initial_state}
      end

      @impl true
      def onconnect(connection, state) do
        state = Map.put(state, :ws_pid, self())

        with :ok <- HealthCheck.run(state.url),
             :ok <- send_start_message(state) do
          case state.handler.handle_connect(state) do
            {:ok, new_state} ->
              {:ok, new_state}

            _ ->
              {:ok, state}
          end
        else
          {:error, reason} ->
            Logger.error("""
            Ogmios reported error: #{reason}\
            Trying reconnection in 5 seconds.
            """)

            {:reconnect, 5_000, state}

          {:incomplete, reason} ->
            Logger.warning("""
            #{reason} \
            Trying reconnection in 5 seconds.
            """)

            {:reconnect, 5_000, state}
        end
      end

      @impl true
      def ondisconnect(reason, state) do
        state = Xogmios.ChainSync.Connection.disconnected(state)

        case state.handler.handle_disconnect(reason, state) do
          # Attempt to reconnect after interval in ms
          {:reconnect, reconnect_interval_in_ms, new_state} ->
            {:reconnect, reconnect_interval_in_ms, new_state}

          # Shut the process down cleanly
          {:close, reason, state} ->
            {:close, reason, state}

          # Disconnect but keeps process alive
          {:ok, state} ->
            {:reconnect, :infinity, state}
        end
      end

      @impl true
      def websocket_handle({:text, raw_message}, _conn, state) do
        case Jason.decode(raw_message) do
          {:ok, message} ->
            handle_message(message, state)

          {:error, reason} ->
            Logger.warning("Error decoding message #{inspect(reason)}")
            {:ok, state}
        end
      end

      @impl true
      def websocket_handle(_message, _conn, state) do
        {:ok, state}
      end

      @impl true
      def websocket_info({:xogmios_call, message, caller, ref}, _conn, state) do
        Xogmios.ChainSync.Connection.handle_call_message(message, caller, ref, state)
      end

      @impl true
      def websocket_info(message, _conn, state) do
        if function_exported?(state.handler, :handle_info, 2) do
          case state.handler.handle_info(message, state) do
            {:ok, :next_block, new_state} ->
              Xogmios.ChainSync.Connection.request_next_block(new_state)

            {:ok, new_state} ->
              {:ok, new_state}

            {:close, new_state} ->
              {:close, "finished", new_state}

            response ->
              Logger.warning("Invalid response from handle_info: #{inspect(response)}")
              {:ok, state}
          end
        else
          Logger.warning("Unhandled info message #{inspect(message)}")
          {:ok, state}
        end
      end

      @impl true
      def websocket_terminate(_arg0, _arg1, _state) do
        :ok
      end
    end
  end
end
