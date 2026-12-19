defmodule TmexAgents.Fixture do
  @moduledoc """
  Recorded screen fixtures: a captured screen (with escapes), the CLI and
  tmux versions it came from, and what `classify/1` should say about it.

  Stored as JSON under `test/fixtures/<handler>/<cli version>/<name>.json`.
  `mix tmex_agents.record` writes them; tests read them with `load/1`.
  """

  @enforce_keys [:name, :handler, :cli_version, :tmux_version, :expect, :screen]
  defstruct @enforce_keys ++ [:recorded_at, :note]

  @type t :: %__MODULE__{}

  @doc "Write a fixture as pretty JSON."
  @spec save(Path.t(), t()) :: :ok
  def save(path, %__MODULE__{} = f) do
    File.mkdir_p!(Path.dirname(path))

    map = %{
      "name" => f.name,
      "handler" => f.handler,
      "cli_version" => f.cli_version,
      "tmux_version" => f.tmux_version,
      "recorded_at" => f.recorded_at,
      "note" => f.note,
      "expect" => encode_expect(f.expect),
      "screen" => %{
        "size" => Tuple.to_list(f.screen.size),
        "cursor" => Tuple.to_list(f.screen.cursor),
        "rows" => f.screen.rows
      }
    }

    File.write!(path, JSON.encode_to_iodata!(map) |> IO.iodata_to_binary() |> pretty())
  end

  @doc "Read a fixture."
  @spec load(Path.t()) :: t()
  def load(path) do
    m = path |> File.read!() |> JSON.decode!()
    s = m["screen"]

    %__MODULE__{
      name: m["name"],
      handler: m["handler"],
      cli_version: m["cli_version"],
      tmux_version: m["tmux_version"],
      recorded_at: m["recorded_at"],
      note: m["note"],
      expect: decode_expect(m["expect"]),
      screen: %Tmex.Screen{
        rows: s["rows"],
        size: List.to_tuple(s["size"]),
        cursor: List.to_tuple(s["cursor"])
      }
    }
  end

  defp encode_expect(a) when is_atom(a), do: Atom.to_string(a)
  defp encode_expect({:draft, t}), do: ["draft", t]
  defp encode_expect({:dialog, k}), do: ["dialog", Atom.to_string(k)]

  defp decode_expect(["draft", t]), do: {:draft, t}
  defp decode_expect(["dialog", k]), do: {:dialog, String.to_atom(k)}
  defp decode_expect(a) when is_binary(a), do: String.to_atom(a)

  # One key per line keeps diffs of re-recorded fixtures readable.
  defp pretty(json) do
    {:ok, term} = JSON.decode(json)
    pp(term, 0) <> "\n"
  end

  defp pp(map, ind) when is_map(map) do
    pad = String.duplicate("  ", ind + 1)

    inner =
      map
      |> Enum.sort()
      |> Enum.map_join(",\n", fn {k, v} -> pad <> JSON.encode!(k) <> ": " <> pp(v, ind + 1) end)

    "{\n" <> inner <> "\n" <> String.duplicate("  ", ind) <> "}"
  end

  defp pp(list, ind) when is_list(list) and list != [] do
    if Enum.all?(list, &is_number/1) do
      JSON.encode!(list)
    else
      pad = String.duplicate("  ", ind + 1)

      "[\n" <>
        Enum.map_join(list, ",\n", &(pad <> pp(&1, ind + 1))) <>
        "\n" <> String.duplicate("  ", ind) <> "]"
    end
  end

  defp pp(other, _), do: JSON.encode!(other)
end
