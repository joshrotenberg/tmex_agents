defmodule TmexAgents.Handler do
  @moduledoc """
  A handler knows one CLI: how to launch it, what its screens look like and
  where its state lives. The driver loop in `TmexAgents.Agent` is shared.

  `classify/1` is the only screen reader, and its result only gates input.
  Turn state and answers come from hooks and the session file.
  """

  alias TmexAgents.{Event, Request}

  @typedoc "What `launch/2` returns."
  @type launch :: %{
          required(:argv) => [String.t()],
          required(:env) => %{String.t() => String.t()},
          required(:unset) => [String.t()],
          required(:cwd) => Path.t(),
          required(:session_id) => String.t() | nil,
          required(:session_file) => Path.t() | nil,
          optional(atom()) => term()
        }

  @typedoc "The hook bridge as a handler sees it."
  @type bridge :: %{
          socket: Path.t(),
          token: String.t(),
          client: [String.t()],
          dir: Path.t()
        }

  @type classification ::
          :ready
          | :busy
          | {:dialog, atom(), map()}
          | {:draft, String.t()}
          | :unknown

  @doc """
  Build the launch arguments, environment and session metadata. Include a
  new session's first prompt after `--` in argv. Launch may write private
  config for pre-seeding. `bridge` says how hooks reach the agent.

  Set `:resume?` for an explicit resume that expects a session-start hook,
  so an exit before that hook can report `:resume_unconfirmed`.
  A resume launch omits `:prompt` from argv. The driver queues it for a
  guarded send after the hook confirms the session and the composer is ready.
  """
  @callback launch(opts :: keyword(), bridge()) :: {:ok, launch()} | {:error, term()}

  @doc "Read the screen. Rows may carry SGR escapes (captured with `-e`)."
  @callback classify(Tmex.Screen.t()) :: classification()

  @doc "True when the composer shows `sent` or a paste placeholder for it."
  @callback paste_echo?(Tmex.Screen.t(), sent :: String.t()) :: boolean()

  @doc "Turn one session file line into events."
  @callback parse_record(line :: binary()) :: [Event.t()]

  @doc "Turn a hook payload into events. `event` is the hook name."
  @callback hook_event(event :: String.t(), payload :: map()) :: [Event.t()]

  @doc "Build a request from a permission hook payload."
  @callback request(payload :: map()) :: Request.t()

  @doc "How to answer a request: hook output, or keys to press."
  @callback answer_request(Request.t(), Request.decision()) ::
              {:hook, map()} | {:keys, [atom() | tuple()]} | {:error, term()}

  @doc "Keys for an interrupt or a stop."
  @callback keys(:interrupt | :stop) :: [atom() | tuple()]

  @doc "What this handler supports."
  @callback capabilities() :: map()

  @doc "CLI versions this handler was checked against."
  @callback versions() :: String.t()
end
