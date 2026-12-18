defmodule TmexAgents.Follower do
  @moduledoc """
  Follows a CLI session file (JSONL) from a byte offset.

  Pure state plus file reads; the agent process calls `read/2` on a timer.
  Complete lines are parsed with the handler's `parse_record/1`; a partial
  last line waits for its newline. Lines over 4 MiB are dropped.

  `open_turn?` tracks the file's own turn boundary: a prompt opens a turn,
  and an end record, an interrupt or an API error closes it. A send needs a
  closed boundary (design "Sending", D5).
  """

  alias TmexAgents.Event

  @max_line 4 * 1024 * 1024
  @chunk 1024 * 1024

  defstruct path: nil, offset: 0, buffer: "", open_turn?: false, size: 0, grew_at: nil

  @type t :: %__MODULE__{
          path: Path.t() | nil,
          offset: non_neg_integer(),
          buffer: binary(),
          open_turn?: boolean(),
          size: non_neg_integer(),
          grew_at: integer() | nil
        }

  @doc "A follower for `path`, starting at `offset` (0 for a new session)."
  @spec new(Path.t() | nil, non_neg_integer()) :: t()
  def new(path, offset \\ 0), do: %__MODULE__{path: path, offset: offset}

  @doc "Switch to another file (for example after `/clear`), from its start."
  @spec switch(t(), Path.t()) :: t()
  def switch(%__MODULE__{} = f, path), do: %{f | path: path, offset: 0, buffer: "", size: 0}

  @doc "The byte position up to which records have been consumed."
  @spec position(t()) :: non_neg_integer()
  def position(%__MODULE__{offset: o, buffer: b}), do: o - byte_size(b)

  @doc """
  Read new complete lines. Returns the follower and the events in file
  order. A file that shrank is reported as `{:error, :truncated}`.
  """
  @spec read(t(), module()) :: {:ok, t(), [Event.t()]} | {:error, :truncated, t()}
  def read(%__MODULE__{path: nil} = f, _handler), do: {:ok, f, []}

  def read(%__MODULE__{} = f, handler) do
    case File.stat(f.path) do
      {:ok, %{size: size}} when size < f.offset ->
        {:error, :truncated, f}

      {:ok, %{size: size}} when size == f.offset ->
        {:ok, f, []}

      {:ok, %{size: size}} ->
        read_from(f, size, handler)

      {:error, _} ->
        {:ok, f, []}
    end
  end

  defp read_from(f, size, handler) do
    case File.open(f.path, [:read, :binary]) do
      {:ok, io} ->
        data =
          try do
            case :file.pread(io, f.offset, min(size - f.offset, @chunk)) do
              {:ok, d} -> d
              _ -> ""
            end
          after
            File.close(io)
          end

        consume(f, data, handler)

      {:error, _} ->
        {:ok, f, []}
    end
  end

  defp consume(f, data, handler) do
    whole = f.buffer <> data
    parts = String.split(whole, "\n")
    {lines, [rest]} = Enum.split(parts, -1)
    rest = if byte_size(rest) > @max_line, do: "", else: rest

    {events, open?} =
      Enum.reduce(lines, {[], f.open_turn?}, fn line, {acc, open?} ->
        if line == "" or byte_size(line) > @max_line do
          {acc, open?}
        else
          evs = handler.parse_record(line)
          {Enum.reverse(evs, acc), boundary(evs, open?)}
        end
      end)

    f = %{
      f
      | offset: f.offset + byte_size(data),
        buffer: rest,
        open_turn?: open?,
        size: f.offset + byte_size(data),
        grew_at: System.monotonic_time(:millisecond)
    }

    {:ok, f, Enum.reverse(events)}
  end

  defp boundary(events, open?) do
    Enum.reduce(events, open?, fn
      %Event{type: :prompt}, _ -> true
      %Event{type: t}, _ when t in [:end_turn, :interrupted, :api_error] -> false
      _, acc -> acc
    end)
  end
end
