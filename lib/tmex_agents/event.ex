defmodule TmexAgents.Event do
  @moduledoc """
  Something that happened to an agent.

  Subscribers receive `{:tmex_agents, agent_pid, %TmexAgents.Event{}}`.

  Types:

    * `:state` - `%{from: state, to: state}`.
    * `:session` - the CLI started or switched sessions (`%{source, session_id, transcript_path}`).
    * `:turn_started` - a turn was delivered (`%{origin: :api | :host | :human, prompt}`).
    * `:text` - assistant text (`%{text, message_id}`).
    * `:tool_use` - `%{name, input, id}`.
    * `:tool_result` - `%{id, error?}`.
    * `:request` / `:request_resolved` - a `TmexAgents.Request` was raised or answered.
    * `:dialog` - the screen shows a dialog or an unknown screen (`%{kind, meta}`).
    * `:attached` / `:detached` - writable clients came or went (`%{writable: n}`).
    * `:exited` - the agent process exited (`%{status, signal}`).
    * `:result` - terminal: the turn completed (`%{text, usage}`).
    * `:error` - terminal: the turn ended otherwise (`%{reason}`), for example
      `:interrupted`, `:exited`, `:stalled`, `:stopped`, `:indeterminate` or
      `{:failed, error, message}`.

  Every turn ends in exactly one terminal event, `:result` or `:error`.

  Handlers also return `t:t/0` from `parse_record/1` and `hook_event/1`, with
  record-level types (`:prompt`, `:end_turn`, `:interrupted`, `:api_error`,
  `:stop`, `:stop_failure`, `:prompt_submitted`, `:permission_request`, ...).
  """

  @enforce_keys [:type]
  defstruct type: nil, turn: nil, data: %{}, source: nil, at: nil

  @type t :: %__MODULE__{
          type: atom(),
          turn: pos_integer() | nil,
          data: map(),
          source: :hook | :file | :screen | :driver | nil,
          at: integer() | nil
        }

  @doc "Build an event stamped with the current system time in milliseconds."
  @spec new(atom(), map(), keyword()) :: t()
  def new(type, data \\ %{}, opts \\ []) do
    %__MODULE__{
      type: type,
      data: data,
      turn: Keyword.get(opts, :turn),
      source: Keyword.get(opts, :source),
      at: System.system_time(:millisecond)
    }
  end

  @doc "True for the two terminal event types."
  @spec terminal?(t()) :: boolean()
  def terminal?(%__MODULE__{type: type}), do: type in [:result, :error]
end
