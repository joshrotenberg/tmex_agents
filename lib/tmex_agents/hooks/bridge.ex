defmodule TmexAgents.Hooks.Bridge do
  @moduledoc """
  The hook bridge: a Unix socket the CLI's hook commands post to.

  One bridge per tmex server, in the server's private directory, mode 0600.
  The hook command is `escript priv/hook_client.escript <socket> <token>
  <event>`; the token names the agent (registered as `{:hook, token}` in
  `TmexAgents.Registry`) and the client also sends `TMUX_PANE`.

  Each connection carries one `{:hook, token, pane, event, payload}` term
  (`{packet, 4}`, decoded with `:safe`). The connection process forwards
  `{:hook, conn, ref, event, payload_map, pane}` to the agent and waits for
  `{:hook_reply, ref, output}`; `output` is written back for the client to
  print. A missing agent, a bad payload or an agent that dies gets an empty
  reply, so the CLI carries on.
  """

  use GenServer
  require Logger

  @reply_timeout_ms 605_000

  @doc "Start or find the bridge for a tmex server. Returns its socket path."
  @spec ensure(Tmex.Server.Info.t()) :: {:ok, Path.t()} | {:error, term()}
  def ensure(%Tmex.Server.Info{} = info) do
    key = {:bridge, info.socket}

    case Registry.lookup(TmexAgents.Registry, key) do
      [{pid, path}] when is_pid(pid) ->
        {:ok, path}

      [] ->
        spec = %{
          id: key,
          start: {__MODULE__, :start_link, [info]},
          restart: :transient
        }

        case DynamicSupervisor.start_child(TmexAgents.BridgeSupervisor, spec) do
          {:ok, pid} -> {:ok, GenServer.call(pid, :path)}
          {:error, {:already_started, pid}} -> {:ok, GenServer.call(pid, :path)}
          {:error, _} = e -> e
        end
    end
  end

  @doc "The socket path a bridge for `info` uses."
  @spec socket_path(Tmex.Server.Info.t()) :: Path.t()
  def socket_path(%Tmex.Server.Info{} = info) do
    tag = :crypto.hash(:sha256, info.socket) |> Base.encode16(case: :lower) |> binary_part(0, 10)
    Path.join(info.dir, "agents-#{tag}.sock")
  end

  # The name is registered before init/1 runs, so two agents starting on the
  # same server at once get one bridge: the loser sees :already_started and
  # never reaches init/1, which would remove the winner's socket file.
  @doc false
  def start_link(info) do
    name = {:via, Registry, {TmexAgents.Registry, {:bridge, info.socket}, socket_path(info)}}
    GenServer.start_link(__MODULE__, info, name: name)
  end

  @impl true
  def init(info) do
    path = socket_path(info)
    _ = File.rm(path)

    opts = [:binary, packet: 4, active: false, ifaddr: {:local, path}, reuseaddr: false]

    with :ok <- Tmex.Server.check_socket_length(path),
         {:ok, listen} <- :gen_tcp.listen(0, opts),
         :ok <- File.chmod(path, 0o600) do
      me = self()
      acceptor = spawn_link(fn -> accept_loop(listen, me) end)
      {:ok, %{path: path, listen: listen, acceptor: acceptor}}
    else
      {:error, reason} -> {:stop, {:bridge, reason}}
    end
  end

  @impl true
  def handle_call(:path, _from, s), do: {:reply, s.path, s}

  @impl true
  def terminate(_reason, s) do
    _ = :gen_tcp.close(s.listen)
    _ = File.rm(s.path)
    :ok
  end

  defp accept_loop(listen, owner) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        pid = spawn(fn -> serve() end)
        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, {:sock, sock})
        accept_loop(listen, owner)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.warning("tmex_agents bridge accept failed: #{inspect(reason)}")
        Process.sleep(50)
        accept_loop(listen, owner)
    end
  end

  defp serve do
    receive do
      {:sock, sock} ->
        out =
          case :gen_tcp.recv(sock, 0, 5_000) do
            {:ok, bin} -> handle(bin)
            _ -> ""
          end

        _ = :gen_tcp.send(sock, :erlang.term_to_binary({:reply, out}))
        :gen_tcp.close(sock)
    after
      5_000 -> :ok
    end
  end

  defp handle(bin) do
    with {:hook, token, pane, event, payload} <- safe_decode(bin),
         [{agent, _}] <- Registry.lookup(TmexAgents.Registry, {:hook, token}),
         {:ok, map} <- decode_json(payload) do
      ref = make_ref()
      mon = Process.monitor(agent)
      send(agent, {:hook, self(), ref, event, map, pane})

      receive do
        {:hook_reply, ^ref, out} ->
          Process.demonitor(mon, [:flush])
          out

        {:DOWN, ^mon, :process, _, _} ->
          ""
      after
        @reply_timeout_ms ->
          Process.demonitor(mon, [:flush])
          ""
      end
    else
      _ -> ""
    end
  end

  defp safe_decode(bin) do
    :erlang.binary_to_term(bin, [:safe])
  rescue
    _ -> :error
  end

  defp decode_json(""), do: {:ok, %{}}

  defp decode_json(payload) do
    case JSON.decode(payload) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> :error
    end
  end
end
