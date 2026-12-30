defmodule TmexAgents.Status do
  @moduledoc """
  A snapshot returned by `TmexAgents.subscribe_status/1` and sent on each
  change as `{:tmex_agents_status, agent, snapshot}`.

  `status` is the driver's state. A running turn can have pending requests,
  and a finished turn can remain visible in `last_turn` while the driver
  is ready again. `lease` and `writable_clients` describe keyboard access.
  `block` summarizes why the driver is blocked, and `exit` describes the
  pane process's exit.

  The turn and request summaries contain identifiers and states. Get turn
  results from `TmexAgents.await/2` and full requests from `TmexAgents.pending/1`.
  """

  alias TmexAgents.Turn

  @labels %{
    starting: "Starting",
    ready: "Ready",
    busy: "Working",
    blocked: "Blocked",
    yielded: "Human control",
    stopped: "Stopped"
  }

  @enforce_keys [:status, :lease, :pane]
  defstruct @enforce_keys ++
              [
                block: nil,
                session_id: nil,
                turn: nil,
                last_turn: nil,
                pending: [],
                writable_clients: 0,
                exit: nil
              ]

  @type turn :: %{id: pos_integer(), status: Turn.status()}
  @type request :: %{id: String.t(), kind: :permission | :question, turn: pos_integer() | nil}
  @type exit :: %{
          required(:status) => non_neg_integer() | :unknown | nil,
          required(:signal) => pos_integer() | String.t() | :killed | nil,
          optional(:reason) => atom()
        }

  @type t :: %__MODULE__{
          status: :starting | :ready | :busy | :blocked | :yielded | :stopped,
          lease: :programmatic | :human | :reconciling,
          pane: Tmex.Pane.t(),
          block: atom() | {:dialog, atom()},
          session_id: String.t() | nil,
          turn: turn() | nil,
          last_turn: turn() | nil,
          pending: [request()],
          writable_clients: non_neg_integer(),
          exit: exit() | nil
        }

  @doc "A short display label. Pending permission and question requests take priority."
  @spec label(t()) :: String.t()
  def label(%__MODULE__{pending: pending, status: status}) do
    cond do
      Enum.any?(pending, &(&1.kind == :permission)) -> "Waiting for permission"
      Enum.any?(pending, &(&1.kind == :question)) -> "Waiting for an answer"
      true -> Map.fetch!(@labels, status)
    end
  end
end
