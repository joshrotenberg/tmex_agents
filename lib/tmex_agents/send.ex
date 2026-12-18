defmodule TmexAgents.Send do
  @moduledoc """
  The guarded send (design "Sending", D4, T6.4), run under the per-pane
  `Tmex.Lock`:

  1. Guard: pane alive and not in copy mode, `classify/1` is `:ready` (no
     dialog, no draft, composer present), no writable person client.
  2. `Tmex.paste/3` as one bracketed paste.
  3. Poll every 50 ms up to 5 s for `paste_echo?/2`.
  4. Guard again: no dialog, and the draft is ours.
  5. `Enter` as its own key.

  Outcomes:

    * `:ok` - Enter was sent. Delivery is proven later from hooks or the file.
    * `{:error, :not_sent, reason}` - nothing was typed.
    * `{:error, :not_submitted, reason}` - text was pasted, Enter withheld;
      the draft is still in the composer.
    * `{:error, :indeterminate, reason}` - unknown whether Enter landed.

  Never retries Enter.
  """

  alias TmexAgents.Screen

  @type outcome :: :ok | {:error, :not_sent | :not_submitted | :indeterminate, term()}

  @doc "Run the guarded send. Options: `:allow_attached` (default false), `:echo_timeout_ms`."
  @spec run(Tmex.Pane.t(), module(), String.t(), keyword()) :: outcome()
  def run(pane, handler, text, opts \\ []) do
    case Tmex.Lock.with_lock(pane, fn -> locked(pane, handler, text, opts) end, timeout_ms: 5_000) do
      {:error, :timeout} -> {:error, :not_sent, :lock_timeout}
      other -> other
    end
  end

  defp locked(pane, handler, text, opts) do
    with :ok <- guard(pane, handler, opts, :before),
         :ok <- paste(pane, text),
         :ok <- wait_echo(pane, handler, text, opts),
         :ok <- guard(pane, handler, opts, {:after, text}) do
      enter(pane)
    end
  end

  @doc "The pre-paste guard alone, for callers that only need to check."
  @spec guard(Tmex.Pane.t(), module(), keyword(), :before | {:after, String.t()}) ::
          :ok | {:error, :not_sent | :not_submitted, term()}
  def guard(pane, handler, opts, stage) do
    kind = if stage == :before, do: :not_sent, else: :not_submitted

    with {:ok, screen} <- capture(pane, kind),
         :ok <- alive(screen, kind),
         :ok <- screen_ok(handler.classify(screen), stage, kind) do
      clients_ok(pane, opts, kind)
    end
  end

  defp capture(pane, kind) do
    case Tmex.capture(pane, escapes: true) do
      {:ok, s} -> {:ok, s}
      {:error, _, reason} -> {:error, kind, {:capture, reason}}
    end
  end

  defp alive(%Tmex.Screen{dead?: true}, kind), do: {:error, kind, :pane_dead}
  defp alive(%Tmex.Screen{in_mode?: true}, kind), do: {:error, kind, :copy_mode}
  defp alive(_, _), do: :ok

  defp screen_ok(:ready, :before, _), do: :ok
  defp screen_ok(other, :before, kind), do: {:error, kind, {:screen, other}}
  defp screen_ok({:draft, _}, {:after, _}, _), do: :ok
  defp screen_ok(other, {:after, _}, kind), do: {:error, kind, {:screen, other}}

  defp clients_ok(pane, opts, kind) do
    if Keyword.get(opts, :allow_attached, false) do
      :ok
    else
      case Tmex.Guard.no_writable_client(pane) do
        :ok -> :ok
        {:error, reason} -> {:error, kind, reason}
      end
    end
  end

  defp paste(pane, text) do
    case Tmex.paste(pane, text) do
      :ok -> :ok
      {:error, :not_sent, r} -> {:error, :not_sent, {:paste, r}}
      {:error, _, r} -> {:error, :indeterminate, {:paste, r}}
    end
  end

  defp wait_echo(pane, handler, text, opts) do
    timeout = Keyword.get(opts, :echo_timeout_ms, 5_000)

    case Tmex.Wait.until(pane, &handler.paste_echo?(&1, text), timeout_ms: timeout, escapes: true) do
      {:ok, _} ->
        # A drawn draft is not always an input box that takes Enter yet (C4).
        Process.sleep(Keyword.get(opts, :settle_ms, 200))
        :ok

      {:error, :timeout, screen} ->
        {:error, :not_submitted, {:no_echo, tail_rows(screen, 6)}}

      {:error, _, reason} ->
        {:error, :not_submitted, {:capture, reason}}
    end
  end

  defp tail_rows(screen, n), do: screen |> Screen.plain_rows() |> Enum.take(-n)

  defp enter(pane) do
    case Tmex.keys(pane, [:enter]) do
      :ok -> :ok
      {:error, :not_sent, r} -> {:error, :not_submitted, {:enter, r}}
      {:error, _, r} -> {:error, :indeterminate, {:enter, r}}
    end
  end
end
