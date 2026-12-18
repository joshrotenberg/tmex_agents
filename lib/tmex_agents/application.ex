defmodule TmexAgents.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: TmexAgents.Registry},
      {Task.Supervisor, name: TmexAgents.TaskSupervisor},
      {DynamicSupervisor, name: TmexAgents.BridgeSupervisor, strategy: :one_for_one},
      {DynamicSupervisor, name: TmexAgents.AgentSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: TmexAgents.Supervisor)
  end
end
