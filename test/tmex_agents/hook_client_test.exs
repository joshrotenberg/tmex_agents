defmodule TmexAgents.HookClientTest do
  use ExUnit.Case, async: true

  # The hook client must pass payload and answer bytes through unchanged.
  # Non-ASCII text used to come out re-encoded (one UTF-8 character became
  # six bytes on the way in, a \x{...} escape on the way out).

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "tmex-agents-hc-" <> Base.encode16(:crypto.strong_rand_bytes(4))
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, client} = TmexAgents.Agent.hook_client()
    %{dir: dir, client: client}
  end

  test "non-ASCII payload and answer pass through unchanged", ctx do
    sock = Path.join(ctx.dir, "b.sock")
    payload = ~s({"last_assistant_message":"line ─ café ✓ 日本"})
    answer = ~s({"decision":{"message":"nein ─ ✓"}}\n)

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: 4, active: false, ifaddr: {:local, sock}])

    server =
      Task.async(fn ->
        {:ok, s} = :gen_tcp.accept(listen, 10_000)
        {:ok, bin} = :gen_tcp.recv(s, 0, 10_000)
        :ok = :gen_tcp.send(s, :erlang.term_to_binary({:reply, answer}))
        :gen_tcp.close(s)
        :erlang.binary_to_term(bin)
      end)

    input = Path.join(ctx.dir, "payload.json")
    File.write!(input, payload)

    {out, 0} = run_client(ctx, input, [sock, "tok", "Stop"])

    assert {:hook, "tok", "%7", "Stop", ^payload} = Task.await(server, 15_000)
    assert out == answer
    :gen_tcp.close(listen)
  end

  test "an unreachable bridge prints nothing and exits 0", ctx do
    input = Path.join(ctx.dir, "payload.json")
    File.write!(input, ~s({"x":"─"}))
    missing = Path.join(ctx.dir, "missing.sock")

    assert {"", 0} = run_client(ctx, input, [missing, "t", "Stop"])
  end

  # Run the client with `input` as its stdin, the way the CLI runs a hook.
  defp run_client(ctx, input, args) do
    System.cmd("sh", ["-c", ~s(exec "$@" < "$0"), input | ctx.client ++ args],
      env: [{"TMUX_PANE", "%7"}]
    )
  end
end
