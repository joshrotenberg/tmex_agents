defmodule TmexAgents.WorkerView do
  @moduledoc """
  A local picker for running agents, grouped by caller-supplied project.

  The picker reads current snapshots when it opens or refreshes. It displays
  the same short labels as the tmux pane indicator.
  """

  alias TmexAgents.Status

  @type worker :: %{project: String.t(), name: String.t(), agent: TmexAgents.agent()}
  @type option :: {:mode, :write | :watch} | {:io, IO.device()}

  @doc """
  Show the picker in a local terminal and attach to the selected worker.

  Detaching returns `:ok`. Quitting the picker returns `:cancelled`.
  Options are the same as for `select/2`.
  """
  @spec run([worker()], [option()]) :: :ok | :cancelled | {:error, term()}
  def run(workers, opts \\ []) do
    with {:ok, command} <- select(workers, opts), do: attach(command)
  end

  @doc """
  Show the picker and return the selected worker's tmux attach command.

  Press a worker's number to select it, `r` to refresh, or `q` to quit.
  `:mode` is `:write` by default or `:watch` for read-only. `:io` sets the
  picker's input and output device (default `:stdio`).
  """
  @spec select([worker()], [option()]) :: {:ok, String.t()} | :cancelled | {:error, term()}
  def select(workers, opts \\ []) do
    io = Keyword.get(opts, :io, :stdio)
    mode = Keyword.get(opts, :mode, :write)

    if mode in [:write, :watch] do
      workers |> Enum.sort_by(&{&1.project, &1.name}) |> show(io, mode)
    else
      {:error, {:invalid_mode, mode}}
    end
  end

  defp show([], io, _mode) do
    IO.puts(io, "No workers.")
    :cancelled
  end

  defp show(workers, io, mode) do
    workers
    |> Enum.with_index(1)
    |> Enum.chunk_by(fn {worker, _} -> worker.project end)
    |> Enum.each(fn [{first, _} | _] = project ->
      IO.puts(io, safe_label(first.project))

      Enum.each(project, fn {worker, number} ->
        IO.puts(io, "  #{number}. #{safe_label(worker.name)}  [#{worker_label(worker.agent)}]")
      end)
    end)

    choose(workers, io, mode)
  end

  defp choose(workers, io, mode) do
    case IO.gets(io, "Attach to worker (number, r refresh, q quit): ") do
      :eof -> :cancelled
      {:error, reason} -> {:error, {:input, reason}}
      line -> choose(String.trim(line), workers, io, mode)
    end
  end

  defp choose("q", _workers, _io, _mode), do: :cancelled
  defp choose("r", workers, io, mode), do: show(workers, io, mode)

  defp choose(input, workers, io, mode) do
    with {number, ""} when number > 0 <- Integer.parse(input),
         {:ok, worker} <- Enum.fetch(workers, number - 1) do
      case attach_command(worker.agent, mode) do
        nil ->
          IO.puts(io, "This worker is unavailable for attach.")
          choose(workers, io, mode)

        command ->
          {:ok, command}
      end
    else
      _ ->
        IO.puts(io, "Choose one of the listed worker numbers.")
        choose(workers, io, mode)
    end
  end

  defp worker_label(agent) do
    agent |> TmexAgents.status() |> Status.label()
  catch
    :exit, _ -> "Unavailable"
  end

  defp attach_command(agent, mode) do
    TmexAgents.attach_command(agent, mode)
  catch
    :exit, _ -> nil
  end

  defp safe_label(label), do: String.replace(label, ~r/[\p{Cc}\p{Cf}]/u, " ")

  defp attach(command) do
    # The attach client needs the BEAM's terminal for stdin and stdout.
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :nouse_stdio,
        :exit_status,
        args: ["-c", "exec " <> command]
      ])

    receive do
      {^port, {:exit_status, 0}} -> :ok
      {^port, {:exit_status, status}} -> {:error, {:attach_failed, status}}
    end
  rescue
    error in ErlangError -> {:error, {:attach_start, error.original}}
  end
end
