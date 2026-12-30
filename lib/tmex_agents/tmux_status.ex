defmodule TmexAgents.TmuxStatus do
  @moduledoc """
  Publishes an agent's short status label to its tmux pane for display.

  Set `pane-border-status` in the window and use `pane_border_format/0` as
  the pane's `pane-border-format`. See the README for the tmux commands.
  The label tracks the driver's state. `TmexAgents.send/2` still checks the
  composer each time before typing.

  The publisher owns its two pane options and clears them when it stops
  while the same program is running. The format falls back to the pane
  title after a respawn and shows `Stopped` for a dead pane.
  """

  use GenServer, restart: :temporary

  alias Tmex.Guard
  alias TmexAgents.Status

  @status_option "@tmex_agent_status"
  @pid_option "@tmex_agent_status_pid"
  @border_format ~S(#{?pane_dead,Stopped,#{?#{==:#{@tmex_agent_status_pid},#{pane_pid}},#{@tmex_agent_status},#{pane_title}}})

  @doc """
  Start publishing from the current snapshot, then follow status updates.

  Starts one publisher per agent. Stop it with `GenServer.stop/1`.
  The publisher also stops when the agent stops or its pane is lost.
  """
  @spec start_link(TmexAgents.agent()) :: GenServer.on_start()
  def start_link(agent) do
    name = {:via, Registry, {TmexAgents.Registry, {__MODULE__, agent}}}
    GenServer.start_link(__MODULE__, agent, name: name)
  end

  @doc "A tmux format for the pane border that shows the published label."
  @spec pane_border_format() :: String.t()
  def pane_border_format, do: @border_format

  @impl true
  def init(agent) do
    Process.flag(:trap_exit, true)
    ref = Process.monitor(agent)

    with {:ok, status} <- subscribe(agent),
         label = Status.label(status),
         :ok <- publish(status.pane, label) do
      {:ok, %{agent: agent, ref: ref, pane: status.pane, label: label}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_info({:tmex_agents_status, agent, %Status{status: :stopped}}, %{agent: agent} = s) do
    {:stop, :normal, s}
  end

  def handle_info(
        {:tmex_agents_status, agent, %Status{pane: pane} = status},
        %{
          agent: agent,
          pane: pane
        } = s
      ) do
    label = Status.label(status)
    if label == s.label, do: {:noreply, s}, else: update_label(s, label)
  end

  def handle_info({:DOWN, ref, :process, agent, _}, %{ref: ref, agent: agent} = s) do
    {:stop, :normal, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, %{pane: pane}) do
    _ =
      guarded(
        pane,
        "set-option -pu -t #{pane.id} #{@status_option} ; " <>
          "set-option -pu -t #{pane.id} #{@pid_option}"
      )

    :ok
  end

  defp subscribe(agent) do
    {:ok, TmexAgents.subscribe_status(agent)}
  catch
    :exit, reason -> {:error, {:agent_unavailable, reason}}
  end

  defp update_label(s, label) do
    case publish(s.pane, label) do
      :ok ->
        {:noreply, %{s | label: label}}

      {:error, {:tmux_status, :not_sent, reason}}
      when reason in [:not_found, :no_server, :dead, :pid_changed, :server_changed] ->
        {:stop, :normal, s}

      {:error, reason} ->
        {:stop, reason, s}
    end
  end

  defp publish(pane, label) do
    guarded(
      pane,
      "set-option -p -t #{pane.id} #{@status_option} #{Guard.quote_format(label)} ; " <>
        "set-option -p -t #{pane.id} #{@pid_option} #{pane.pid}"
    )
  end

  defp guarded(pane, command) do
    case Guard.run(pane, command, :write, refuse_in_mode: false) do
      {:ok, _} -> :ok
      {:error, kind, reason} -> {:error, {:tmux_status, kind, reason}}
    end
  end
end
