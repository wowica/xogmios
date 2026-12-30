defmodule Xogmios.ChainSync.Cursor do
  @moduledoc false
  # Keeps the position of a client on the chain, so that the client can continue
  # from that position after a reconnection.
  #
  # The cursor keeps the most recent points and two points far back. A rollback
  # on Cardano cannot be deeper than 2160 blocks (the security parameter `k`).
  # `far` is deeper than that, or it is the oldest point that the client knows.
  # The interval is larger than `k` because the count includes blocks that a
  # rollback removed.

  @recent_points 10
  @far_interval 3_000

  @type point :: {slot :: non_neg_integer(), id :: String.t()} | :origin
  @type t :: %__MODULE__{
          recent: [point()],
          mid: point() | nil,
          far: point() | nil,
          blocks_since_mid: non_neg_integer(),
          synced?: boolean(),
          next_block?: boolean()
        }

  # synced?     - an intersection was found on the current connection
  # next_block? - the client wants the next block
  defstruct recent: [],
            mid: nil,
            far: nil,
            blocks_since_mid: 0,
            synced?: false,
            next_block?: true

  @doc "Converts a point (or a block) from Ogmios. Returns `nil` if it has no slot."
  @spec to_point(map() | String.t()) :: point() | nil
  # The strings are copied because they refer to the full message from the
  # server. Without a copy, each point keeps a full block in memory.
  def to_point(%{"slot" => slot, "id" => id}), do: {slot, :binary.copy(id)}
  def to_point("origin"), do: :origin
  def to_point(_), do: nil

  @doc "Returns the last known point."
  @spec last(t()) :: point() | nil
  def last(%__MODULE__{recent: [point | _]}), do: point
  def last(%__MODULE__{}), do: nil

  @doc "Returns the known points, newest first."
  @spec points(t()) :: [point()]
  def points(%__MODULE__{} = cursor) do
    (cursor.recent ++ [cursor.mid, cursor.far])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc "Adds the point of a processed block."
  @spec forward(t(), point() | nil) :: t()
  def forward(%__MODULE__{} = cursor, nil), do: cursor
  def forward(%__MODULE__{recent: []} = cursor, point), do: backward(cursor, point)

  def forward(%__MODULE__{} = cursor, point) do
    cursor = %{
      cursor
      | recent: Enum.take([point | cursor.recent], @recent_points),
        blocks_since_mid: cursor.blocks_since_mid + 1
    }

    if cursor.blocks_since_mid >= @far_interval do
      %{cursor | far: cursor.mid, mid: point, blocks_since_mid: 0}
    else
      cursor
    end
  end

  @doc "Moves back to `point` and removes all the points after it."
  @spec backward(t(), point() | nil) :: t()
  def backward(%__MODULE__{} = cursor, nil), do: cursor

  def backward(%__MODULE__{} = cursor, point) do
    recent = Enum.filter(cursor.recent, &before?(&1, point))
    far = if before?(cursor.far, point), do: cursor.far, else: point

    {mid, blocks_since_mid} =
      if before?(cursor.mid, point), do: {cursor.mid, cursor.blocks_since_mid}, else: {far, 0}

    %{cursor | recent: [point | recent], mid: mid, far: far, blocks_since_mid: blocks_since_mid}
  end

  defp before?(nil, _point), do: false
  defp before?(_point, :origin), do: false
  defp before?(:origin, _point), do: true
  defp before?({slot, _}, {other_slot, _}), do: slot < other_slot
end
