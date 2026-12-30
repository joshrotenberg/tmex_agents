defmodule TmexAgents.Agent do
  @moduledoc """
  One driven agent: a GenServer that owns the pane, the hook token, the
  session file follower, the current turn, pending requests and the
  keyboard lease. Started by `TmexAgents.start/3` under
  `TmexAgents.AgentSupervisor`.

  States: `:starting` -> `:ready` <-> `:busy` -> `:stopped`, with `:blocked`
  (a dialog, an unknown screen, a left-over draft or lost tracking) and
  `:yielded` (a person holds the keyboard) as side states. Only `:ready`
  accepts a send.

  A turn ends at the first of: Stop or StopFailure hook, an end, interrupt
  or API-error record in the session file, pane death, stall timeout, or
  `stop/1`. Each turn emits exactly one terminal event (`:result` or
  `:error`).
  """

  use GenServer, restart: :temporary
  require Logger

  alias TmexAgents.{Event, Follower, Hooks.Bridge, Request, Send, Status, Turn}

  @ready_hold_ms 1_500
  @tick_ms 200
  @settle_end_ms 400
  @stop_hold_ms 1_000
  @keep_turns 20

  defguardp resume_pending?(s)
            when s.started? == false and is_map_key(s.launch, :resume?) and s.launch.resume?

  @doc false
  def start_link({server, handler, opts}),
    do: GenServer.start_link(__MODULE__, {server, handler, opts})

  ## Init

  @impl true
  def init({server, handler, opts}) do
    Process.flag(:trap_exit, true)
    info = if is_struct(server, Tmex.Server.Info), do: server, else: Tmex.Server.info(server)

    with {:ok, bridge_sock} <- Bridge.ensure(info),
         {:ok, client} <- hook_client(),
         token = random(),
         dir = Path.join(info.dir, "agent-" <> token),
         :ok <- File.mkdir(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, _} <- Registry.register(TmexAgents.Registry, {:hook, token}, nil),
         bridge = %{socket: bridge_sock, token: token, client: client, dir: dir},
         {:ok, launch} <- handler.launch(opts, bridge),
         {:ok, pane} <- spawn_pane(info, launch, opts) do
      offset = file_size(launch.session_file)
      now = now()

      state = %{
        handler: handler,
        opts: opts,
        info: info,
        launch: launch,
        pane: pane,
        token: token,
        dir: dir,
        status: :starting,
        block: nil,
        lease: :programmatic,
        started?: false,
        started_at: now,
        follower: Follower.new(launch.session_file, offset),
        turn: nil,
        turns: [],
        next_id: 1,
        awaiting: %{},
        pending_send: nil,
        delivery_timer: nil,
        requests: %{},
        subscribers: %{},
        status_subscribers: %{},
        writable: 0,
        tick: 0,
        last_activity: now,
        stable_ready: nil,
        exit: nil,
        tmeta: %{texts: [], end: nil, stop: nil, delivered?: false}
      }

      state =
        case Keyword.get(opts, :prompt) do
          nil -> state
          p -> new_turn(state, p, :api, offset, initial_prompt_status(launch)) |> elem(0)
        end

      Process.send_after(self(), :tick, @tick_ms)
      {:ok, state}
    else
      {:error, kind, reason} -> {:stop, {kind, reason}}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp initial_prompt_status(%{resume?: true}), do: :queued
  defp initial_prompt_status(_launch), do: :submitted

  @doc false
  def hook_client do
    script = Application.app_dir(:tmex_agents, "priv/hook_client.escript")

    case System.find_executable("escript") do
      nil -> {:error, :escript_not_found}
      escript -> {:ok, [escript, script]}
    end
  end

  @doc false
  def spawn_pane(info, launch, opts) do
    argv = ["/usr/bin/env"] ++ Enum.flat_map(launch.unset, &["-u", &1]) ++ launch.argv
    spawn_opts = [cwd: launch.cwd, env: launch.env] ++ Keyword.take(opts, [:size, :log, :session])
    Tmex.spawn(info, argv, spawn_opts)
  end

  ## Calls

  @impl true
  def handle_call(message, from, s), do: message |> call(from, s) |> publish_status(s)

  defp call(:info, _from, s) do
    {:reply,
     %{
       status: s.status,
       block: s.block,
       lease: s.lease,
       pane: s.pane,
       session_id: s.launch.session_id,
       session_file: s.follower.path,
       config_dir: Map.get(s.launch, :config_dir),
       turn: s.turn,
       pending: Map.values(s.requests) |> Enum.map(& &1.request),
       writable_clients: s.writable,
       exit: s.exit
     }, s}
  end

  defp call({:send, text, kind}, from, s) do
    with :ok <- check_text(text, kind),
         :ok <- check_ready(s),
         {:ok, s} <- clean_boundary(s) do
      {:noreply, start_send(s, text, kind, from)}
    else
      {:error, reason, s} -> {:reply, {:error, :not_sent, reason}, s}
      {:error, reason} -> {:reply, {:error, :not_sent, reason}, s}
    end
  end

  defp call({:await, id}, from, s) do
    case find_turn(s, id) do
      nil ->
        {:reply, {:error, :no_turn}, s}

      %Turn{} = t ->
        if Turn.done?(t), do: {:reply, {:ok, t}, s}, else: {:noreply, add_waiter(s, t.id, from)}
    end
  end

  defp call(:pending, _from, s), do: {:reply, {:ok, pending_requests(s)}, s}

  defp call({:respond, id, decision}, _from, s) do
    case Map.pop(s.requests, id) do
      {nil, _} ->
        {:reply, {:error, :unknown_request}, s}

      {%{request: req, conn: conn, ref: ref}, rest} ->
        case s.handler.answer_request(req, decision) do
          {:hook, map} ->
            send(conn, {:hook_reply, ref, JSON.encode!(map)})
            s = emit(%{s | requests: rest}, :request_resolved, %{id: id, decision: decision})
            {:reply, :ok, touch(s)}

          {:keys, _} ->
            {:reply, {:error, :unsupported}, s}

          {:error, _} = e ->
            {:reply, e, s}
        end
    end
  end

  defp call({:subscribe, pid}, _from, s) do
    {:reply, :ok, %{s | subscribers: add_subscriber(s.subscribers, pid)}}
  end

  defp call({:unsubscribe, pid}, _from, s) do
    {:reply, :ok, %{s | subscribers: remove_subscriber(s.subscribers, pid)}}
  end

  defp call(:status, _from, s), do: {:reply, status(s), s}

  defp call({:subscribe_status, pid}, _from, s) do
    {:reply, status(s), %{s | status_subscribers: add_subscriber(s.status_subscribers, pid)}}
  end

  defp call({:unsubscribe_status, pid}, _from, s) do
    {:reply, :ok, %{s | status_subscribers: remove_subscriber(s.status_subscribers, pid)}}
  end

  defp call({:attach_command, mode}, _from, s) do
    {:reply, Tmex.attach_command(s.pane, readonly: mode == :watch), s}
  end

  defp call(:interrupt, _from, s) when resume_pending?(s) and s.status != :stopped,
    do: {:reply, {:error, :not_sent, :resume_unconfirmed}, s}

  defp call(:interrupt, _from, s) do
    if s.status == :stopped do
      {:reply, {:error, :not_sent, :stopped}, s}
    else
      {:reply, send_interrupt(s), touch(s)}
    end
  end

  defp call(:yield, _from, s) do
    cond do
      s.pending_send != nil ->
        {:reply, {:error, :sending}, s}

      s.status == :stopped ->
        {:reply, {:error, :stopped}, s}

      s.block == :resume_session_mismatch ->
        {:reply, {:error, :resume_session_mismatch}, s}

      true ->
        {:reply, :ok,
         s |> Map.put(:lease, :human) |> set_status(:yielded) |> fail_queued(:yielded)}
    end
  end

  defp call(:reclaim, _from, s) when resume_pending?(s) and s.status != :stopped,
    do: {:reply, {:error, :resume_unconfirmed}, s}

  defp call(:reclaim, _from, %{status: :yielded} = s) do
    s = %{s | lease: :reconciling} |> read_file()

    with :ok <- if(s.turn || s.follower.open_turn?, do: {:error, :turn_open}, else: :ok),
         {:ok, screen} <- capture(s),
         :ready <- s.handler.classify(screen) do
      {:reply, :ok, s |> Map.put(:lease, :programmatic) |> set_status(:ready)}
    else
      {:error, reason} -> {:reply, {:error, reason}, %{s | lease: :human}}
      other -> {:reply, {:error, {:not_clean, other}}, %{s | lease: :human}}
    end
  end

  defp call(:reclaim, _from, s), do: {:reply, {:error, {:not_yielded, s.status}}, s}

  defp call(:stop, _from, s) do
    s = finish(s, :stopped, :stopped)
    s = shutdown_pane(s)
    {:stop, :normal, :ok, set_status(s, :stopped)}
  end

  ## Sending

  defp check_text(text, kind) when is_binary(text) do
    cond do
      String.trim(text) == "" -> {:error, :blank}
      kind == :prompt and String.starts_with?(text, ["/", "!"]) -> {:error, :use_command}
      kind == :command and not String.starts_with?(text, "/") -> {:error, :not_a_command}
      kind == :command and String.contains?(text, "\n") -> {:error, :multiline_command}
      true -> :ok
    end
  end

  defp check_text(_, _), do: {:error, :not_binary}

  defp check_ready(%{status: :ready, pending_send: nil, turn: nil}), do: :ok
  defp check_ready(%{status: status, block: block}), do: {:error, {:state, status, block}}

  # The file must show no open turn. A Stop hook can arrive just before the
  # end record is written, so re-read briefly before refusing.
  defp clean_boundary(s, tries \\ 30) do
    s = read_file(s)

    cond do
      not s.follower.open_turn? ->
        {:ok, s}

      tries == 0 ->
        {:error, :turn_open, s}

      true ->
        Process.sleep(50)
        clean_boundary(s, tries - 1)
    end
  end

  defp start_send(s, text, kind, from) do
    offset = Follower.position(s.follower)
    {s, turn_id} = send_turn(s, text, kind, offset)

    pane = s.pane
    handler = s.handler
    send_opts = Keyword.take(s.opts, [:allow_attached, :echo_timeout_ms, :settle_ms])

    task =
      Task.Supervisor.async_nolink(TmexAgents.TaskSupervisor, fn ->
        Send.run(pane, handler, text, send_opts)
      end)

    s = %{s | pending_send: %{from: from, ref: task.ref, kind: kind, turn: turn_id, text: text}}
    s |> touch() |> set_status(:busy)
  end

  defp send_turn(%{turn: %Turn{status: :queued} = turn} = s, _text, :prompt, offset),
    do: {put_turn(s, %{turn | status: :sending, offset: offset, started_at: now()}), turn.id}

  defp send_turn(s, text, :prompt, offset), do: new_turn(s, text, :api, offset, :sending)
  defp send_turn(s, _text, :command, _offset), do: {s, nil}

  defp send_resume_prompt(%{turn: %Turn{prompt: text}} = s) do
    with :ok <- check_text(text, :prompt),
         {:ok, %{status: :starting, turn: %Turn{status: :queued}} = s} <- clean_boundary(s) do
      start_send(s, text, :prompt, nil)
    else
      {:error, reason, s} -> fail_queued(s, reason)
      {:error, reason} -> fail_queued(s, reason)
      {:ok, s} -> s
    end
  end

  defp send_interrupt(s) do
    case Tmex.Lock.with_lock(s.pane, fn -> Tmex.keys(s.pane, s.handler.keys(:interrupt)) end) do
      {:error, :timeout} -> {:error, :not_sent, :lock_timeout}
      other -> other
    end
  end

  defp send_done(%{status: :stopped, pending_send: %{from: nil}} = s, _outcome),
    do: %{s | pending_send: nil}

  defp send_done(s, outcome) do
    %{from: from, kind: kind, turn: turn_id} = s.pending_send
    s = %{s | pending_send: nil}

    case {kind, outcome} do
      {:prompt, :ok} ->
        prompt_sent(s, from, turn_id)

      {:command, :ok} ->
        GenServer.reply(from, :ok)
        %{s | stable_ready: nil}

      {_, {:error, :not_sent, reason}} ->
        s |> refuse_send(from, turn_id, :not_sent, reason) |> set_status(:ready)

      {_, {:error, :not_submitted, reason}} ->
        s |> block({:draft_left, reason}) |> refuse_send(from, turn_id, :not_submitted, reason)

      {_, {:error, :indeterminate, reason}} ->
        send_reply(from, {:error, :indeterminate, reason})
        s |> block({:indeterminate, reason}) |> finish(:indeterminate, :indeterminate)
    end
  end

  defp refuse_send(s, nil, _turn_id, kind, reason), do: finish(s, :failed, {kind, reason})

  defp refuse_send(s, from, turn_id, kind, reason) do
    GenServer.reply(from, {:error, kind, reason})
    drop_turn(s, turn_id)
  end

  defp send_reply(nil, _result), do: :ok
  defp send_reply(from, result), do: GenServer.reply(from, result)

  defp prompt_sent(s, from, turn_id) do
    turn = s.turn

    cond do
      turn && turn.id == turn_id && s.tmeta.delivered? ->
        s = put_turn(s, %{turn | status: :running})
        send_reply(from, {:ok, public(s.turn)})
        emit(s, :turn_started, %{origin: :api, prompt: turn.prompt}, turn.id)

      turn && turn.id == turn_id ->
        timer = Process.send_after(self(), {:delivery_timeout, turn_id}, delivery_timeout(s))
        s = put_turn(s, %{turn | status: :submitted})
        %{s | delivery_timer: timer, pending_send: nil} |> Map.put(:reply_to, {turn_id, from})

      true ->
        # The turn already ended (pane died); report what happened.
        send_reply(from, {:error, :indeterminate, :turn_ended_before_delivery})
        s
    end
  end

  defp delivery_timeout(s), do: Keyword.get(s.opts, :delivery_timeout_ms, 30_000)

  ## Info: hooks, task results, ticks

  @impl true
  def handle_info(message, s), do: message |> receive_info(s) |> publish_status(s)

  defp receive_info({:hook, conn, ref, event, _payload, _pane}, s)
       when resume_pending?(s) and
              (event != "SessionStart" or s.block == :resume_session_mismatch or
                 s.status == :stopped) do
    send(conn, {:hook_reply, ref, ""})
    {:noreply, s}
  end

  defp receive_info({:hook, conn, ref, event, payload, _pane}, s) do
    events = s.handler.hook_event(event, payload)

    s =
      if event == "PermissionRequest" do
        raise_request(s, conn, ref, payload)
      else
        send(conn, {:hook_reply, ref, ""})
        s
      end

    {:noreply, s |> touch() |> apply_events(events)}
  end

  defp receive_info({ref, outcome}, %{pending_send: %{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, send_done(s, outcome)}
  end

  defp receive_info({:DOWN, ref, :process, _, reason}, %{pending_send: %{ref: ref}} = s) do
    {:noreply, send_done(s, {:error, :indeterminate, {:send_crashed, reason}})}
  end

  defp receive_info({:DOWN, _mon, :process, pid, _}, s) do
    {:noreply,
     %{
       s
       | subscribers: Map.delete(s.subscribers, pid),
         status_subscribers: Map.delete(s.status_subscribers, pid)
     }}
  end

  defp receive_info({:delivery_timeout, id}, %{turn: %Turn{id: id, status: :submitted}} = s) do
    s = reply_pending(s, {:error, :indeterminate, :no_delivery_proof})
    {:noreply, s |> finish(:indeterminate, :indeterminate) |> block(:no_delivery_proof)}
  end

  defp receive_info({:delivery_timeout, _}, s), do: {:noreply, s}

  defp receive_info(:tick, s) do
    s = %{s | tick: s.tick + 1}
    s = s |> read_file() |> settle_end() |> check_pane() |> check_screen() |> check_stall()

    if s.status != :stopped or s.exit == nil, do: Process.send_after(self(), :tick, @tick_ms)
    {:noreply, s}
  end

  defp receive_info({:EXIT, _, _}, s), do: {:noreply, s}
  defp receive_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    if s.exit == nil, do: _ = Tmex.kill(s.pane)

    Enum.each(s.requests, fn {_, %{conn: c, ref: r}} -> send(c, {:hook_reply, r, ""}) end)
    _ = File.rm_rf(s.dir)
    :ok
  end

  ## Events

  defp apply_events(s, events), do: Enum.reduce(events, s, &apply_event(&2, &1))

  defp apply_event(s, %Event{type: :session_start, data: %{session_id: reported}})
       when resume_pending?(s) and reported != s.launch.session_id do
    s |> block(:resume_session_mismatch) |> fail_queued(:resume_session_mismatch)
  end

  defp apply_event(s, %Event{type: :session_start, data: d}) do
    # A CLI that assigns the session id itself (Codex) reports it here, and
    # again whenever it switches threads.
    assigned? = Map.get(s.handler.capabilities(), :session_id) == :assigned

    s =
      if is_binary(d.session_id) and (s.launch.session_id == nil or assigned?),
        do: %{s | launch: %{s.launch | session_id: d.session_id}},
        else: s

    follower = session_follower(s, d.transcript_path)
    emit(%{s | started?: true, follower: follower}, :session, d)
  end

  defp apply_event(s, %Event{type: type, data: d}) when type in [:prompt_submitted, :prompt] do
    s = fail_queued(s, :turn_open)

    case s.turn do
      %Turn{status: st} = t when st in [:sending, :submitted] ->
        merged? = normalize(d.text) != normalize(t.prompt)
        t = %{t | merged?: merged? or t.merged?}
        deliver(s, t)

      %Turn{} ->
        s

      nil ->
        origin = if s.lease == :human or s.writable > 0, do: :human, else: :host
        {s, id} = new_turn(s, d.text, origin, Follower.position(s.follower), :running)

        s
        |> set_status(if s.status == :yielded, do: :yielded, else: :busy)
        |> emit(:turn_started, %{origin: origin, prompt: d.text}, id)
    end
  end

  defp apply_event(s, %Event{type: :text, data: d} = e) do
    s =
      case s.turn do
        %Turn{} -> add_text(s, d.message_id, d.text)
        nil -> s
      end

    forward(s, e)
  end

  defp apply_event(s, %Event{type: t} = e) when t in [:tool_use, :tool_result], do: forward(s, e)

  defp apply_event(s, %Event{type: :end_turn, data: d}) do
    case s.turn do
      %Turn{status: :running} ->
        put_meta(s, :end, {d.message_id, d.usage, now()})

      _ ->
        s
    end
  end

  # The Stop hook usually arrives before the end record is in the file. Read
  # the file first so text events and usage land before the result; if the
  # end record is still missing, hold the result briefly (settle_end).
  defp apply_event(s, %Event{type: :stop, data: d}) do
    case s.turn do
      %Turn{status: st} when st in [:running, :submitted] ->
        s = read_file(s)

        cond do
          s.turn == nil -> s
          s.tmeta.end != nil -> finish(s, :completed, d.text)
          true -> put_meta(s, :stop, {d.text, now()})
        end

      _ ->
        s
    end
  end

  defp apply_event(s, %Event{type: :stop_failure, data: d}) do
    if s.turn, do: finish(s, :failed, {:failed, d.error, d.message}), else: s
  end

  defp apply_event(s, %Event{type: :api_error, data: d}) do
    if s.turn, do: finish(s, :failed, {:failed, :api_error, d.text}), else: s
  end

  defp apply_event(s, %Event{type: :interrupted}) do
    if s.turn, do: finish(s, :interrupted, :interrupted), else: s
  end

  defp apply_event(s, _), do: s

  defp session_follower(s, path) when is_binary(path) and path != s.follower.path do
    # The initial resume hook can point to an existing transcript elsewhere.
    if resume_pending?(s),
      do: Follower.new(path, file_size(path)),
      else: Follower.switch(s.follower, path)
  end

  defp session_follower(s, _path), do: s.follower

  defp deliver(s, %Turn{status: :sending} = t),
    do: s |> put_turn(t) |> put_meta(:delivered?, true)

  defp deliver(s, %Turn{status: :submitted} = t) do
    if s.delivery_timer, do: Process.cancel_timer(s.delivery_timer)
    s = %{put_turn(s, %{t | status: :running}) | delivery_timer: nil}
    s = reply_pending(s, {:ok, public(s.turn)})
    emit(s, :turn_started, %{origin: t.origin, prompt: t.prompt}, t.id)
  end

  defp reply_pending(s, msg) do
    case Map.pop(s, :reply_to) do
      {{_id, from}, s} ->
        send_reply(from, msg)
        s

      {nil, s} ->
        s
    end
  end

  defp raise_request(s, conn, ref, payload) do
    req = %{s.handler.request(payload) | id: random(), turn: s.turn && s.turn.id, at: now()}
    s = %{s | requests: Map.put(s.requests, req.id, %{request: req, conn: conn, ref: ref})}
    emit(s, :request, %{request: req}, req.turn)
  end

  ## Turns

  defp new_turn(s, prompt, origin, offset, status) do
    id = s.next_id

    t = %Turn{
      id: id,
      agent: self(),
      origin: origin,
      prompt: prompt,
      status: status,
      offset: offset,
      started_at: now()
    }

    {%{s | turn: t, next_id: id + 1, tmeta: %{texts: [], end: nil, stop: nil, delivered?: false}},
     id}
  end

  defp put_turn(s, t), do: %{s | turn: t}

  defp drop_turn(s, nil), do: s
  defp drop_turn(%{turn: %Turn{id: id}} = s, id), do: %{s | turn: nil}
  defp drop_turn(s, _), do: s

  defp put_meta(s, key, value), do: %{s | tmeta: Map.put(s.tmeta, key, value)}

  defp fail_queued(%{turn: %Turn{status: :queued}} = s, reason),
    do: finish(s, :failed, {:not_sent, reason})

  defp fail_queued(s, _reason), do: s

  defp add_text(s, mid, text) do
    texts = s.tmeta.texts
    if {mid, text} in texts, do: s, else: put_meta(s, :texts, texts ++ [{mid, text}])
  end

  defp file_text(s, mid) do
    s.tmeta.texts |> Enum.filter(fn {m, _} -> m == mid end) |> Enum.map_join("\n", &elem(&1, 1))
  end

  # End the current turn with one terminal event.
  defp finish(%{turn: nil} = s, _status, _detail), do: s

  defp finish(%{turn: t} = s, status, detail) do
    if s.delivery_timer, do: Process.cancel_timer(s.delivery_timer)

    usage = end_usage(s)
    t = %{ended_turn(t, status, detail) | usage: usage}

    s =
      if t.status == :completed,
        do: emit(s, :result, %{text: t.text, usage: usage}, t.id),
        else: emit(s, :error, %{reason: detail}, t.id)

    s =
      reply_pending(
        s,
        if(status == :indeterminate, do: {:error, :indeterminate, detail}, else: {:ok, t})
      )

    {waiters, awaiting} = Map.pop(s.awaiting, t.id, [])
    Enum.each(waiters, &GenServer.reply(&1, {:ok, t}))

    # Requests of an ended turn can no longer be answered.
    Enum.each(s.requests, fn {_, %{conn: c, ref: r}} -> send(c, {:hook_reply, r, ""}) end)

    s = %{
      s
      | turn: nil,
        delivery_timer: nil,
        awaiting: awaiting,
        requests: %{},
        turns: Enum.take([t | s.turns], @keep_turns)
    }

    if s.exit != nil or s.status in [:stopped, :blocked, :yielded],
      do: s,
      else: set_status(s, :ready)
  end

  defp end_usage(s) do
    case s.tmeta.end do
      {_mid, usage, _} -> usage
      _ -> nil
    end
  end

  defp ended_turn(t, status, detail) do
    t =
      case status do
        :completed when is_binary(detail) -> %{t | status: :completed, text: detail}
        :completed -> %{t | status: :completed, text: ""}
        _ -> %{t | status: status, error: detail}
      end

    %{t | ended_at: now()}
  end

  defp public(%Turn{} = t), do: t

  defp find_turn(s, id) do
    cur = s.turn && public(s.turn)

    cond do
      id in [nil, :current] and cur != nil -> cur
      id in [nil, :current] -> List.first(s.turns)
      cur != nil and cur.id == id -> cur
      true -> Enum.find(s.turns, &(&1.id == id))
    end
  end

  defp add_waiter(s, id, from),
    do: %{s | awaiting: Map.update(s.awaiting, id, [from], &[from | &1])}

  ## Periodic checks

  defp read_file(s) when resume_pending?(s), do: s

  defp read_file(s) do
    case Follower.read(s.follower, s.handler) do
      {:ok, f, []} ->
        %{s | follower: f}

      {:ok, f, events} ->
        %{s | follower: f} |> touch() |> apply_events(events)

      {:error, :truncated, f} ->
        Logger.warning("tmex_agents: session file shrank: #{f.path}")

        s
        |> block(:file_truncated)
        |> fail_queued(:file_truncated)
        |> finish(:indeterminate, :file_truncated)
    end
  end

  # An end record ends the turn once the file has been quiet for a moment,
  # unless the Stop hook ended it first (C6 "hold the end briefly").
  defp settle_end(%{turn: %Turn{}, tmeta: %{stop: {text, at}}} = s) do
    if s.tmeta.end != nil or now() - at >= @stop_hold_ms,
      do: finish(s, :completed, text),
      else: s
  end

  defp settle_end(%{turn: %Turn{}} = s) do
    case s.tmeta.end do
      {mid, _usage, at} ->
        quiet? = now() - at >= @settle_end_ms and (s.follower.grew_at || 0) <= mono_of(at)
        if quiet?, do: finish(s, :completed, file_text(s, mid)), else: s

      nil ->
        s
    end
  end

  defp settle_end(s), do: s

  # grew_at is monotonic; turn stamps are system time. Compare durations.
  defp mono_of(sys_ms), do: System.monotonic_time(:millisecond) - (now() - sys_ms)

  defp check_pane(%{exit: nil} = s) do
    if rem(s.tick, 3) == 0 do
      case Tmex.state(s.pane) do
        {:ok, %{dead?: true} = st} ->
          exited(s, %{status: st.status, signal: st.signal})

        {:ok, _} ->
          check_clients(s)

        {:error, _, reason} when reason in [:not_found, :server_changed, :pid_changed, :dead] ->
          exited(s, %{status: nil, signal: nil, reason: reason})

        {:error, _, _} ->
          s
      end
    else
      s
    end
  end

  defp check_pane(s), do: s

  defp exited(s, detail) do
    detail = resume_exit_detail(s, detail)
    s = %{s | exit: detail}
    s = s |> fail_queued({:exited, detail}) |> finish(:exited, {:exited, detail})
    s = emit(s, :exited, detail)
    set_status(s, :stopped)
  end

  defp resume_exit_detail(%{started?: false, launch: %{resume?: true}}, detail),
    do: Map.put_new(detail, :reason, :resume_unconfirmed)

  defp resume_exit_detail(_s, detail), do: detail

  defp check_clients(s) do
    case Tmex.clients(s.pane) do
      {:ok, clients} ->
        n = Enum.count(clients, &(not &1.readonly? and not &1.control_mode?))

        cond do
          n > 0 and s.writable == 0 -> emit(%{s | writable: n}, :attached, %{writable: n})
          n == 0 and s.writable > 0 -> emit(%{s | writable: 0}, :detached, %{writable: 0})
          true -> %{s | writable: n}
        end

      _ ->
        s
    end
  end

  defp check_screen(%{status: :starting} = s) do
    elapsed = now() - s.started_at

    cond do
      elapsed > Keyword.get(s.opts, :startup_timeout_ms, 60_000) ->
        s |> block(:startup_timeout) |> fail_queued(:startup_timeout)

      rem(s.tick, 2) == 1 ->
        s

      true ->
        starting_screen(s, capture_classify(s))
    end
  end

  defp check_screen(%{status: :blocked, block: {:dialog, _, _}} = s) do
    if rem(s.tick, 2) == 0, do: dialog_screen(s, capture_classify(s)), else: s
  end

  # After an untracked command, wait for the screen to read ready for a
  # second with no open turn in the file.
  defp check_screen(%{status: :busy, turn: nil, pending_send: nil} = s) do
    case capture_classify(s) do
      :ready when not s.follower.open_turn? ->
        cond do
          s.stable_ready == nil -> %{s | stable_ready: now()}
          now() - s.stable_ready >= 1_000 -> %{s | stable_ready: nil} |> set_status(:ready)
          true -> s
        end

      {:dialog, kind, meta} ->
        s |> block({:dialog, kind, meta}) |> emit(:dialog, %{kind: kind, meta: meta})

      _ ->
        %{s | stable_ready: nil}
    end
  end

  defp check_screen(s), do: s

  defp starting_screen(s, {:dialog, kind, meta}) do
    s |> block({:dialog, kind, meta}) |> emit(:dialog, %{kind: kind, meta: meta})
  end

  defp starting_screen(%{started?: true, turn: %Turn{status: :queued}} = s, :ready),
    do: send_resume_prompt(s)

  defp starting_screen(%{turn: %Turn{status: :queued}} = s, :busy), do: s

  defp starting_screen(%{started?: true} = s, :ready) do
    if s.turn, do: set_status(s, :busy), else: set_status(s, :ready)
  end

  defp starting_screen(%{started?: true} = s, :busy), do: set_status(s, :busy)

  defp starting_screen(s, _screen) when resume_pending?(s), do: s

  # A CLI whose SessionStart hook fires only on the first prompt (Codex):
  # ready once the idle screen has held for a moment.
  defp starting_screen(%{started?: false} = s, :ready) do
    if Map.get(s.handler.capabilities(), :ready_without_hook, false) do
      cond do
        s.stable_ready == nil ->
          %{s | stable_ready: now()}

        now() - s.stable_ready >= @ready_hold_ms ->
          %{s | stable_ready: nil, started?: true} |> set_status(:ready)

        true ->
          s
      end
    else
      s
    end
  end

  # The idle screen must hold: any other sample restarts the wait.
  defp starting_screen(%{started?: false} = s, _), do: %{s | stable_ready: nil}
  defp starting_screen(s, _), do: s

  defp dialog_screen(s, screen) when resume_pending?(s) and screen in [:ready, :busy],
    do: set_status(s, :starting)

  defp dialog_screen(%{turn: %Turn{status: :queued}} = s, screen) when screen in [:ready, :busy],
    do: set_status(s, :starting)

  defp dialog_screen(s, :ready) do
    s |> Map.put(:block, nil) |> set_status(if s.turn, do: :busy, else: :ready)
  end

  defp dialog_screen(s, :busy), do: s |> Map.put(:block, nil) |> set_status(:busy)
  defp dialog_screen(s, _), do: s

  defp check_stall(%{turn: %Turn{status: :running}} = s) do
    limit = Keyword.get(s.opts, :stall_timeout_ms, :timer.minutes(15))

    if map_size(s.requests) == 0 and now() - s.last_activity > limit,
      do: finish(s, :stalled, :stalled),
      else: s
  end

  defp check_stall(s), do: s

  defp capture(s) do
    case Tmex.capture(s.pane, escapes: true) do
      {:ok, screen} -> {:ok, screen}
      {:error, _, reason} -> {:error, {:capture, reason}}
    end
  end

  defp capture_classify(s) do
    case capture(s) do
      {:ok, screen} -> s.handler.classify(screen)
      _ -> :unknown
    end
  end

  defp shutdown_pane(s) when resume_pending?(s), do: s

  defp shutdown_pane(%{exit: nil} = s) do
    _ = Tmex.keys(s.pane, s.handler.keys(:stop), interval_ms: 300)
    deadline = System.monotonic_time(:millisecond) + 5_000
    wait_dead(s, deadline)
  end

  defp shutdown_pane(s), do: s

  defp wait_dead(s, deadline) do
    case Tmex.state(s.pane) do
      {:ok, %{dead?: true} = st} ->
        _ = Tmex.kill(s.pane)
        %{s | exit: %{status: st.status, signal: st.signal}}

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(100)
          wait_dead(s, deadline)
        else
          _ = Tmex.kill(s.pane)
          %{s | exit: %{status: nil, signal: :killed}}
        end
    end
  end

  ## Status subscriptions

  defp add_subscriber(subscribers, pid),
    do: Map.put_new_lazy(subscribers, pid, fn -> Process.monitor(pid) end)

  defp remove_subscriber(subscribers, pid) do
    case Map.pop(subscribers, pid) do
      {nil, rest} ->
        rest

      {monitor, rest} ->
        Process.demonitor(monitor, [:flush])
        rest
    end
  end

  # Publish after a callback has applied all changes, so a snapshot cannot
  # show a finished turn alongside requests that were cleared with it.
  defp publish_status({:reply, _, next} = result, previous),
    do: notify_status(result, previous, next)

  defp publish_status({:noreply, next} = result, previous),
    do: notify_status(result, previous, next)

  defp publish_status({:stop, _, _, next} = result, previous),
    do: notify_status(result, previous, next)

  defp notify_status(result, _, %{status_subscribers: subscribers})
       when map_size(subscribers) == 0,
       do: result

  defp notify_status(result, previous, next) do
    snapshot = status(next)

    if snapshot != status(previous) do
      Enum.each(next.status_subscribers, fn {pid, _} ->
        send(pid, {:tmex_agents_status, self(), snapshot})
      end)
    end

    result
  end

  defp status(s) do
    %Status{
      status: s.status,
      block: block_summary(s.block),
      lease: s.lease,
      pane: s.pane,
      session_id: s.launch.session_id,
      turn: turn_summary(s.turn),
      last_turn: turn_summary(List.first(s.turns)),
      pending: Enum.map(pending_requests(s), &Map.take(&1, [:id, :kind, :turn])),
      writable_clients: s.writable,
      exit: s.exit
    }
  end

  defp block_summary({:dialog, kind, _}), do: {:dialog, kind}
  defp block_summary({kind, _}), do: kind
  defp block_summary(reason), do: reason

  defp turn_summary(nil), do: nil
  defp turn_summary(%Turn{id: id, status: status}), do: %{id: id, status: status}

  defp pending_requests(s) do
    s.requests |> Map.values() |> Enum.map(& &1.request) |> Enum.sort_by(& &1.at)
  end

  ## Helpers

  defp block(s, reason), do: %{s | block: reason} |> set_status(:blocked)

  defp set_status(%{status: same} = s, same), do: s

  defp set_status(s, to) do
    s = if to != :blocked, do: %{s | block: nil}, else: s
    emit(%{s | status: to}, :state, %{from: s.status, to: to, block: s.block})
  end

  defp emit(s, type, data, turn \\ nil) do
    e = Event.new(type, data, turn: turn || (s.turn && s.turn.id), source: :driver)
    Enum.each(s.subscribers, fn {pid, _} -> send(pid, {:tmex_agents, self(), e}) end)
    s
  end

  defp forward(s, %Event{} = e) do
    e = %{e | turn: s.turn && s.turn.id}
    Enum.each(s.subscribers, fn {pid, _} -> send(pid, {:tmex_agents, self(), e}) end)
    s
  end

  defp touch(s), do: %{s | last_activity: now()}

  defp normalize(nil), do: ""
  defp normalize(t), do: t |> String.replace(~r/\s+/u, " ") |> String.trim()

  defp file_size(nil), do: 0

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: n}} -> n
      _ -> 0
    end
  end

  defp now, do: System.system_time(:millisecond)
  defp random, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @doc false
  def request_struct, do: %Request{}
end
