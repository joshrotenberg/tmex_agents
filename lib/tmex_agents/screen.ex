defmodule TmexAgents.Screen do
  @moduledoc """
  Helpers for screens captured with `capture-pane -e`: strip escapes, and
  tell dim (SGR 2) text from normal text.
  """

  @csi ~r/\e\[[0-9;?]*[ -\/]*[@-~]/
  @osc ~r/\e\][^\a\e]*(\a|\e\\)/

  @doc "Rows without escape sequences."
  @spec plain_rows(Tmex.Screen.t() | [String.t()]) :: [String.t()]
  def plain_rows(%Tmex.Screen{rows: rows}), do: plain_rows(rows)
  def plain_rows(rows) when is_list(rows), do: Enum.map(rows, &plain/1)

  @doc "A row without escape sequences."
  @spec plain(String.t()) :: String.t()
  def plain(row), do: row |> String.replace(@osc, "") |> String.replace(@csi, "")

  @doc """
  The row as `{grapheme, dim?}` cells. SGR 2 starts dim; 0 and 22 end it.
  The parameters of 38, 48 and 58 (colours) are skipped, so a colour index
  of 2 is not read as dim.
  """
  @spec cells(String.t()) :: [{String.t(), boolean()}]
  def cells(row), do: cells(row, false, [])

  defp cells(<<>>, _dim, acc), do: Enum.reverse(acc)

  defp cells(<<"\e[", rest::binary>>, dim, acc) do
    case Regex.run(~r/\A([0-9;?]*)([ -\/]*)([@-~])/, rest, capture: :all_but_first) do
      [params, inter, final] ->
        skip = byte_size(params) + byte_size(inter) + byte_size(final)
        rest2 = binary_part(rest, skip, byte_size(rest) - skip)
        dim = if final == "m", do: sgr(params, dim), else: dim
        cells(rest2, dim, acc)

      nil ->
        cells(rest, dim, acc)
    end
  end

  defp cells(<<"\e", rest::binary>>, dim, acc), do: cells(rest, dim, acc)

  defp cells(bin, dim, acc) do
    case String.next_grapheme(bin) do
      {g, rest} -> cells(rest, dim, [{g, dim} | acc])
      nil -> Enum.reverse(acc)
    end
  end

  defp sgr("", _dim), do: false

  defp sgr(params, dim) do
    params
    |> String.split(";")
    |> Enum.map(&Integer.parse/1)
    |> Enum.map(fn
      {n, _} -> n
      :error -> 0
    end)
    |> walk(dim)
  end

  defp walk([], dim), do: dim
  defp walk([0 | rest], _), do: walk(rest, false)
  defp walk([2 | rest], _), do: walk(rest, true)
  defp walk([22 | rest], _), do: walk(rest, false)
  defp walk([c, 5, _ | rest], dim) when c in [38, 48, 58], do: walk(rest, dim)
  defp walk([c, 2, _, _, _ | rest], dim) when c in [38, 48, 58], do: walk(rest, dim)
  defp walk([_ | rest], dim), do: walk(rest, dim)

  @doc """
  True when every non-blank cell from column `from` on is dim and there is
  at least one. A ghost suggestion or placeholder in a composer reads so.
  """
  @spec dim_after?(String.t(), non_neg_integer()) :: boolean()
  def dim_after?(row, from) do
    tail = row |> cells() |> Enum.drop(from) |> Enum.reject(fn {g, _} -> blank?(g) end)
    tail != [] and Enum.all?(tail, fn {_, dim} -> dim end)
  end

  @doc "True for space, no-break space and empty."
  @spec blank?(String.t()) :: boolean()
  def blank?(g), do: g in ["", " ", " ", "\t"]

  @doc "True for a horizontal rule of at least 8 box-drawing dashes."
  @spec rule?(String.t()) :: boolean()
  def rule?(row), do: String.contains?(row, String.duplicate("─", 8))
end
