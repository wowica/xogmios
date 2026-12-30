defmodule Xogmios.ChainSyncReconnectTest do
  use ExUnit.Case
  import ExUnit.CaptureLog

  alias ChainSync.RawServer

  @moduletag :capture_log

  defmodule Client do
    use Xogmios, :chain_sync

    def start_link(opts), do: Xogmios.start_chain_sync_link(__MODULE__, opts)

    @impl true
    def handle_block(block, state) do
      send(state.test, {:block, block["id"]})
      if state[:pause], do: {:ok, state}, else: {:ok, :next_block, state}
    end

    @impl true
    def handle_rollback(point, state) do
      send(state.test, {:rollback, point})
      {:ok, :next_block, state}
    end

    @impl true
    def handle_disconnect(reason, state) do
      send(state.test, {:disconnect, reason})

      case state[:on_disconnect] do
        nil -> {:reconnect, 10, state}
        :stay -> {:ok, state}
        :close -> {:close, reason, state}
      end
    end

    @impl true
    # There is no other clause, to prove that no internal message gets here.
    def handle_info(:next, state), do: {:ok, :next_block, state}
  end

  defmodule DefaultClient do
    use Xogmios, :chain_sync

    def start_link(opts), do: Xogmios.start_chain_sync_link(__MODULE__, opts)

    @impl true
    def handle_block(_block, state), do: {:ok, :next_block, state}
  end

  setup do
    {:ok, url} = RawServer.start_link(self())
    %{url: url}
  end

  defp point(n), do: %{"slot" => n, "id" => "block#{n}"}

  defp start_client(url, opts \\ []) do
    start_supervised!({Client, [url: url, test: self()] ++ opts})
  end

  defp assert_connected do
    assert_receive {:connected, conn}, 1_000
    conn
  end

  defp assert_request(conn, method) do
    assert_receive {:request, ^conn, %{"method" => ^method} = request}, 1_000
    request
  end

  defp send_intersection(conn, point) do
    RawServer.reply(conn, %{
      "method" => "findIntersection",
      "result" => %{"intersection" => point, "tip" => point(99)}
    })
  end

  defp send_backward(conn, point, id \\ nil) do
    RawServer.reply(conn, %{
      "method" => "nextBlock",
      "id" => id,
      "result" => %{"direction" => "backward", "point" => point, "tip" => point(99)}
    })
  end

  defp send_block(conn, n) do
    RawServer.reply(conn, %{
      "method" => "nextBlock",
      "result" => %{"direction" => "forward", "block" => point(n), "tip" => point(99)}
    })

    id = "block#{n}"
    assert_receive {:block, ^id}, 1_000
  end

  # Completes the first sync at `start`
  defp first_sync(conn, start) do
    assert %{"id" => "initial_sync"} = assert_request(conn, "nextBlock")
    send_backward(conn, "origin", "initial_sync")
    assert_request(conn, "findIntersection")
    continue_at(conn, start)
  end

  defp continue_at(conn, start) do
    send_intersection(conn, start)
    assert %{"id" => "next_block_start"} = assert_request(conn, "nextBlock")
    send_backward(conn, start, "next_block_start")
    assert_request(conn, "nextBlock")
  end

  defp sync_blocks(conn, range) do
    for n <- range do
      send_block(conn, n)
      assert_request(conn, "nextBlock")
    end
  end

  for close <- [:close_frame, :close, :close_in_frame] do
    test "continues from the last processed block after #{close}", %{url: url} do
      pid = start_client(url)
      conn = assert_connected()
      first_sync(conn, point(1))
      sync_blocks(conn, 2..4)

      apply(RawServer, unquote(close), [conn])
      assert_receive {:disconnect, {:remote, :closed}}, 1_000

      conn = assert_connected()
      request = assert_request(conn, "findIntersection")
      assert request["params"]["points"] == [point(4), point(3), point(2), point(1)]

      continue_at(conn, point(4))
      sync_blocks(conn, 5..5)

      refute_received {:rollback, _}
      refute_received {:disconnect, _}
      assert Process.alive?(pid)
    end
  end

  test "reconnects many times", %{url: url} do
    pid = start_client(url)
    conn = assert_connected()
    first_sync(conn, point(1))

    Enum.reduce(2..20, conn, fn n, conn ->
      sync_blocks(conn, n..n)
      RawServer.close_frame(conn)
      conn = assert_connected()
      assert_request(conn, "findIntersection")
      continue_at(conn, point(n))
      conn
    end)

    assert Process.alive?(pid)
  end

  test "reconnects after a socket error", %{url: url} do
    pid = start_client(url)
    conn = assert_connected()
    first_sync(conn, point(1))

    send(pid, {:tcp_error, :socket, :etimedout})
    assert_receive {:disconnect, {:error, :etimedout}}
    assert_request(assert_connected(), "findIntersection")
    assert Process.alive?(pid)
  end

  test "reconnects when a send fails", %{url: url} do
    pid = start_client(url)
    conn = assert_connected()
    first_sync(conn, point(1))

    # The server closes the socket, but the client did not see it yet.
    :sys.suspend(pid)
    send(pid, :keepalive)

    :sys.replace_state(pid, fn {name, data} ->
      data |> elem(1) |> :websocket_req.socket() |> :gen_tcp.close()
      {name, data}
    end)

    :sys.resume(pid)

    assert_receive {:disconnect, {:error, :closed}}
    assert_request(assert_connected(), "findIntersection")
    assert Process.alive?(pid)
  end

  test "keeps the start point when no block was processed", %{url: url} do
    start_client(url)
    conn = assert_connected()
    first_sync(conn, point(1))

    RawServer.close_frame(conn)
    request = assert_request(assert_connected(), "findIntersection")
    assert request["params"]["points"] == [point(1)]
  end

  test "rolls back when the last block is not on the chain anymore", %{url: url} do
    start_client(url)
    conn = assert_connected()
    first_sync(conn, point(1))
    sync_blocks(conn, 2..4)
    RawServer.close_frame(conn)

    conn = assert_connected()
    assert_request(conn, "findIntersection")
    send_intersection(conn, point(2))

    expected = point(2)
    assert_receive {:rollback, ^expected}
    assert_request(conn, "nextBlock")

    # The node confirms the intersection. The client does not roll back again.
    send_backward(conn, point(2))
    assert_request(conn, "nextBlock")
    refute_received {:rollback, _}

    # The points after the rollback are removed.
    sync_blocks(conn, 5..5)
    RawServer.close_frame(conn)
    request = assert_request(assert_connected(), "findIntersection")
    assert request["params"]["points"] == [point(5), point(2), point(1)]
  end

  test "stops when there is no intersection", %{url: url} do
    pid = start_client(url)
    ref = Process.monitor(pid)
    conn = assert_connected()
    first_sync(conn, point(1))
    RawServer.close_frame(conn)

    conn = assert_connected()
    assert_request(conn, "findIntersection")

    log =
      capture_log(fn ->
        RawServer.reply(conn, %{
          "method" => "findIntersection",
          "error" => %{"code" => 1000, "message" => "No intersection found."}
        })

        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
      end)

    assert log =~ "found no intersection"
    refute_received {:request, ^conn, %{"method" => "nextBlock"}}
  end

  test "does not request a block after a reconnection if the client paused", %{url: url} do
    pid = start_client(url, pause: true)
    conn = assert_connected()
    first_sync(conn, point(1))
    send_block(conn, 2)
    RawServer.close_frame(conn)

    conn = assert_connected()
    assert_request(conn, "findIntersection")
    send_intersection(conn, point(2))
    refute_receive {:request, ^conn, %{"method" => "nextBlock"}}, 100

    send(pid, :next)
    assert_request(conn, "nextBlock")
  end

  test "a block request during a disconnection is sent after it", %{url: url} do
    pid = start_client(url, pause: true)
    conn = assert_connected()
    first_sync(conn, point(1))
    send_block(conn, 2)
    RawServer.close_frame(conn)

    conn = assert_connected()
    send(pid, :next)
    assert_request(conn, "findIntersection")
    refute_receive {:request, ^conn, %{"method" => "nextBlock"}}, 100
    continue_at(conn, point(2))
  end

  test "stays disconnected when handle_disconnect returns :ok", %{url: url} do
    pid = start_client(url, on_disconnect: :stay)
    conn = assert_connected()
    first_sync(conn, point(1))
    RawServer.close_frame(conn)

    assert_receive {:disconnect, _}
    refute_receive {:connected, _}, 200
    assert Process.alive?(pid)

    # A request while there is no connection does not stop the process.
    send(pid, :next)
    assert {:disconnected, _} = :sys.get_state(pid)
  end

  test "calls handle_disconnect one time when it returns :close" do
    pid = start_client("ws://localhost:1/", on_disconnect: :close)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    assert_received {:disconnect, {:error, :econnrefused}}
    refute_received {:disconnect, _}
  end

  test "retries when the server is not available" do
    pid = start_client("ws://localhost:1/")
    for _ <- 1..3, do: assert_receive({:disconnect, {:error, :econnrefused}}, 1_000)
    assert Process.alive?(pid)
  end

  test "reconnects by default", %{url: url} do
    pid = start_supervised!({DefaultClient, url: url})
    conn = assert_connected()
    first_sync(conn, point(1))

    log =
      capture_log(fn ->
        RawServer.close_frame(conn)
        assert_receive {:connected, _}, 6_000
      end)

    assert log =~ "Trying reconnection in 5 seconds"
    assert Process.alive?(pid)
  end

  test "returns an error for an unsupported URL scheme" do
    assert {:error, {{:unsupported_url_scheme, "https"}, _}} =
             start_supervised({Client, url: "https://localhost", test: self()})
  end
end
