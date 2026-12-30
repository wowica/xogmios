defmodule Xogmios.ChainSync.CursorTest do
  use ExUnit.Case, async: true

  alias Xogmios.ChainSync.Cursor

  defp point(n), do: {n, "block#{n}"}

  defp sync(cursor, range), do: Enum.reduce(range, cursor, &Cursor.forward(&2, point(&1)))

  test "keeps recent points, newest first, and points far back" do
    points = %Cursor{} |> Cursor.backward(:origin) |> sync(1..20) |> Cursor.points()
    assert points == Enum.map(20..11//-1, &point/1) ++ [:origin]
  end

  test "always has a point deeper than the largest possible rollback" do
    Enum.reduce(1..10_000, Cursor.backward(%Cursor{}, :origin), fn n, cursor ->
      cursor = Cursor.forward(cursor, point(n))

      case List.last(Cursor.points(cursor)) do
        :origin -> :ok
        {slot, _} -> assert n - slot > 2160 and n - slot <= 6_000
      end

      assert length(Cursor.points(cursor)) <= 12
      cursor
    end)
  end

  test "a rollback removes all the points after it" do
    cursor = %Cursor{} |> Cursor.backward(point(1)) |> sync(2..7_000)

    assert [{5_000, _} | rest] = cursor |> Cursor.backward(point(5_000)) |> Cursor.points()
    assert Enum.all?(rest, fn {slot, _} -> slot < 5_000 end)

    assert cursor |> Cursor.backward(point(0)) |> Cursor.points() == [point(0)]
    assert cursor |> Cursor.backward(:origin) |> Cursor.points() == [:origin]
  end

  test "ignores blocks without a slot" do
    assert Cursor.to_point(%{"id" => "ebb"}) == nil
    assert Cursor.forward(%Cursor{}, nil) == %Cursor{}
  end
end
