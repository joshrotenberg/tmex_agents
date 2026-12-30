defmodule TmexAgents.Turn do
  @moduledoc """
  One prompt and its answer.

  A first prompt on resume starts as `:queued` while the driver verifies
  the session and waits for a ready composer.
  `status` moves `:sending` -> `:submitted` -> `:running` and ends in one of
  `:completed`, `:interrupted`, `:failed`, `:exited`, `:stalled`, `:stopped`
  or `:indeterminate`. Only `:completed` carries `text` as the answer.
  A resumed first prompt that could not be submitted has `:failed` status
  with a `{:not_sent, reason}` or `{:not_submitted, reason}` error.

  `origin` is `:api` for a turn this library sent, `:host` for one the CLI
  started on its own (a finished background task), and `:human` for one a
  person typed while attached or holding the keyboard.
  """

  defstruct id: nil,
            agent: nil,
            origin: :api,
            prompt: nil,
            status: :sending,
            text: nil,
            error: nil,
            usage: nil,
            offset: 0,
            merged?: false,
            started_at: nil,
            ended_at: nil

  @type status ::
          :queued
          | :sending
          | :submitted
          | :running
          | :completed
          | :interrupted
          | :failed
          | :exited
          | :stalled
          | :stopped
          | :indeterminate

  @type t :: %__MODULE__{
          id: pos_integer(),
          agent: pid() | nil,
          origin: :api | :host | :human,
          prompt: String.t() | nil,
          status: status(),
          text: String.t() | nil,
          error: term(),
          usage: map() | nil,
          offset: non_neg_integer(),
          merged?: boolean(),
          started_at: integer() | nil,
          ended_at: integer() | nil
        }

  @doc "True once the turn has ended."
  @spec done?(t()) :: boolean()
  def done?(%__MODULE__{status: s}), do: s not in [:queued, :sending, :submitted, :running]
end
