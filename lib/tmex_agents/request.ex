defmodule TmexAgents.Request do
  @moduledoc """
  Something the agent is waiting on: a permission prompt or a question.

  Requests live in the agent process and are answered at most once with
  `TmexAgents.respond/3`.
  """

  defstruct id: nil, kind: :permission, tool: nil, input: %{}, turn: nil, raw: %{}, at: nil

  @type t :: %__MODULE__{
          id: String.t() | nil,
          kind: :permission | :question,
          tool: String.t() | nil,
          input: map(),
          turn: pos_integer() | nil,
          raw: map(),
          at: integer() | nil
        }

  @typedoc """
  An answer. `:allow_once` and `:allow` allow the call as asked; `{:allow,
  input}` allows it with a changed input; `{:answers, map}` answers a
  question (`%{"question text" => "option label"}`); `:deny` and
  `{:deny, message}` refuse it.
  """
  @type decision ::
          :allow_once | :allow | {:allow, map()} | {:answers, map()} | :deny | {:deny, String.t()}
end
