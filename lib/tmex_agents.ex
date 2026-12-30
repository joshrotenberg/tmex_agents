defmodule TmexAgents do
  @moduledoc """
  Drive agent TUIs (Claude Code first) through tmux, with the full
  interactive feature set, and let a person watch or take over.

  Turn state and answers come from the CLI's hooks and session file; the
  screen is read only to decide whether it is safe to type. See the README
  for the rules and `TmexAgents.Claude` for launch options.

      {:ok, server} = Tmex.Server.start_link(mode: :detached, name: :agents)

      {:ok, agent} =
        TmexAgents.start(server, TmexAgents.Claude,
          cwd: "/work/repo",
          model: "haiku",
          allowed_tools: ["Read", "Grep", "Glob"],
          prompt: "Summarize the README"
        )

      {:ok, %TmexAgents.Turn{status: :completed, text: text}} = TmexAgents.await(agent)
  """

  alias TmexAgents.{Agent, Request, Status, Turn}

  @type agent :: pid()
  @type send_error :: {:error, :not_sent | :not_submitted | :indeterminate, term()}

  @call_timeout 60_000

  @doc """
  Start an agent on a tmex server (a `Tmex.Server` pid or name, or its
  `Tmex.Server.Info`) with a handler module and its options. Returns once
  the pane is spawned; the agent is `:starting` until the CLI is ready.

  Driver options, besides the handler's: `:size`, `:log`, `:startup_timeout_ms`
  (60 s), `:delivery_timeout_ms` (30 s), `:stall_timeout_ms` (15 min),
  `:allow_attached` (type even while a writable person client is attached,
  default false), `:echo_timeout_ms` (5 s).
  """
  @spec start(GenServer.server() | Tmex.Server.Info.t(), module(), keyword()) ::
          DynamicSupervisor.on_start_child()
  def start(server, handler, opts) do
    DynamicSupervisor.start_child(TmexAgents.AgentSupervisor, {Agent, {server, handler, opts}})
  end

  @doc """
  Send a prompt. Returns `{:ok, turn}` once delivery is proven by a hook or
  the session file, or an error saying whether anything was typed. Refused
  unless the agent is `:ready` (never queued, never typed mid-turn).
  """
  @spec send(agent(), String.t(), keyword()) :: {:ok, Turn.t()} | send_error()
  def send(agent, text, opts \\ []) do
    GenServer.call(agent, {:send, text, :prompt}, Keyword.get(opts, :timeout, @call_timeout))
  end

  @doc """
  Type a slash command (`"/compact"`) through the same guarded path. Untracked:
  `:ok` means Enter was sent; the agent is `:busy` until the screen reads
  ready again, or `:blocked` if the command opened a picker or dialog.
  """
  @spec command(agent(), String.t(), keyword()) :: :ok | send_error()
  def command(agent, text, opts \\ []) do
    GenServer.call(agent, {:send, text, :command}, Keyword.get(opts, :timeout, @call_timeout))
  end

  @doc """
  Wait for a turn to end. Takes the agent (its current turn, else the last
  one) or a `%Turn{}`. Option `:timeout` (default `:infinity`).
  """
  @spec await(agent() | Turn.t(), keyword()) :: {:ok, Turn.t()} | {:error, :no_turn}
  def await(agent_or_turn, opts \\ [])

  def await(%Turn{agent: agent, id: id}, opts),
    do: GenServer.call(agent, {:await, id}, Keyword.get(opts, :timeout, :infinity))

  def await(agent, opts),
    do: GenServer.call(agent, {:await, :current}, Keyword.get(opts, :timeout, :infinity))

  @doc "Requests the agent is waiting on."
  @spec pending(agent()) :: {:ok, [Request.t()]}
  def pending(agent), do: GenServer.call(agent, :pending)

  @doc "Answer a pending request once. `{:error, :unknown_request}` if it is not pending."
  @spec respond(agent(), String.t(), Request.decision()) :: :ok | {:error, term()}
  def respond(agent, id, decision), do: GenServer.call(agent, {:respond, id, decision})

  @doc "Receive `{:tmex_agents, agent, %TmexAgents.Event{}}` messages."
  @spec subscribe(agent()) :: :ok
  def subscribe(agent), do: GenServer.call(agent, {:subscribe, self()})

  @doc "Stop receiving events."
  @spec unsubscribe(agent()) :: :ok
  def unsubscribe(agent), do: GenServer.call(agent, {:unsubscribe, self()})

  @doc "Read the current status snapshot."
  @spec status(agent()) :: Status.t()
  def status(agent), do: GenServer.call(agent, :status)

  @doc """
  Subscribe to status changes and return the current snapshot in one call.

  Subsequent changes arrive as `{:tmex_agents_status, agent, %TmexAgents.Status{}}`
  messages in the caller's mailbox. Each update is a full snapshot.
  This subscription is independent of `subscribe/1`.
  """
  @spec subscribe_status(agent()) :: Status.t()
  def subscribe_status(agent), do: GenServer.call(agent, {:subscribe_status, self()})

  @doc "Stop receiving status updates. Messages already in the mailbox remain."
  @spec unsubscribe_status(agent()) :: :ok
  def unsubscribe_status(agent), do: GenServer.call(agent, {:unsubscribe_status, self()})

  @doc """
  A shell command that attaches a person: `:write` (default) or `:watch`
  (read-only). The driver refuses to type while a writable client is attached.
  """
  @spec attach_command(agent(), :write | :watch) :: String.t() | nil
  def attach_command(agent, mode \\ :write), do: GenServer.call(agent, {:attach_command, mode})

  @doc "Hand the keyboard to a person; sends are refused until `reclaim/1`."
  @spec yield(agent()) :: :ok | {:error, term()}
  def yield(agent), do: GenServer.call(agent, :yield)

  @doc """
  Take the keyboard back after reconciling: no open turn in the file and a
  ready screen with no draft. Otherwise stays yielded and says why.
  """
  @spec reclaim(agent()) :: :ok | {:error, term()}
  def reclaim(agent), do: GenServer.call(agent, :reclaim)

  @doc "Press the handler's interrupt key. The turn's end comes from the session file."
  @spec interrupt(agent()) :: Tmex.outcome()
  def interrupt(agent), do: GenServer.call(agent, :interrupt)

  @doc "Stop the agent: end any turn, quit the CLI, kill the pane. Idempotent."
  @spec stop(agent()) :: :ok
  def stop(agent) do
    GenServer.call(agent, :stop, 15_000)
  catch
    :exit, _ -> :ok
  end

  @doc "State, lease, pane, session id and file, current turn, pending requests."
  @spec info(agent()) :: map()
  def info(agent), do: GenServer.call(agent, :info)
end
