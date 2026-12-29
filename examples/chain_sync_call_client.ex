Mix.install([{:xogmios, path: "."}])

defmodule ChainSyncCallClient do
  @moduledoc """
  This module demonstrates how to use `ChainSync.call/2` to query
  the ChainSync process from an external process.

  It syncs from the Conway era, counts incoming blocks, and exposes
  a `get_block_count/1` function that uses `ChainSync.call/2` to
  retrieve the current count.

  ## Usage

      elixir examples/chain_sync_call_client.ex

  """

  use Xogmios, :chain_sync

  def start_link(opts) do
    initial_state = [block_count: 0, sync_from: :conway]
    opts = Keyword.merge(opts, initial_state)
    Xogmios.start_chain_sync_link(__MODULE__, opts)
  end

  @doc """
  Returns the current block count from the ChainSync process.
  """
  def get_block_count(pid) do
    Xogmios.ChainSync.call(pid, :get_block_count)
  end

  @impl true
  def handle_block(_block, state) do
    {:ok, :next_block, %{state | block_count: state.block_count + 1}}
  end

  @impl true
  def handle_info(:get_block_count, state) do
    {:reply, state.block_count, state}
  end
end

# --- Script ---

ogmios_url = System.fetch_env!("OGMIOS_URL")
{:ok, pid} = ChainSyncCallClient.start_link(url: ogmios_url)

# Poll the block count every 5 seconds from a separate process
spawn(fn ->
  Stream.interval(5_000)
  |> Enum.each(fn _ ->
    case ChainSyncCallClient.get_block_count(pid) do
      {:ok, count} -> IO.puts("Block count: #{count}")
      {:error, reason} -> IO.puts("Error: #{inspect(reason)}")
    end
  end)
end)

# Keep the main process alive
Process.sleep(:infinity)
