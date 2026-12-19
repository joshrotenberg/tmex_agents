#!/usr/bin/env escript
%%! -noinput
%% tmex_agents hook client.
%%
%% Usage: hook_client.escript <bridge socket> <agent token> <hook event>
%%
%% Reads the hook payload from stdin and posts it, with TMUX_PANE, to the
%% agent's bridge over a Unix socket. Prints whatever the bridge answers
%% (hook output JSON, for example a PermissionRequest decision) and exits 0.
%% If the bridge cannot be reached it prints nothing and exits 0, so the CLI
%% carries on as if no hook were configured.
%%
%% Payload and answer are UTF-8 JSON. Both go through /dev/stdin and
%% /dev/stdout opened raw, never through the io server: its encoding
%% handling depends on the OTP release and the locale, and has re-encoded
%% every non-ASCII byte. -noinput keeps the io server from reading stdin
%% ahead of us.
-mode(compile).

main([Sock, Token, Event]) ->
    Payload = read_stdin(),
    Pane = case os:getenv("TMUX_PANE") of
               false -> <<>>;
               P -> list_to_binary(P)
           end,
    Msg = term_to_binary({hook, list_to_binary(Token), Pane, list_to_binary(Event), Payload}),
    case gen_tcp:connect({local, Sock}, 0, [binary, {packet, 4}, {active, false}], 2000) of
        {ok, S} ->
            ok = gen_tcp:send(S, Msg),
            case gen_tcp:recv(S, 0, 610000) of
                {ok, Bin} ->
                    case decode(Bin) of
                        {reply, Out} when is_binary(Out) -> write_stdout(Out);
                        _ -> ok
                    end;
                _ ->
                    ok
            end,
            gen_tcp:close(S);
        _ ->
            ok
    end,
    halt(0);
main(_) ->
    halt(0).

decode(Bin) ->
    try binary_to_term(Bin, [safe])
    catch _:_ -> error
    end.

read_stdin() ->
    case file:open("/dev/stdin", [read, raw, binary]) of
        {ok, F} ->
            Data = read_all(F, []),
            _ = file:close(F),
            Data;
        _ ->
            <<>>
    end.

read_all(F, Acc) ->
    case file:read(F, 65536) of
        {ok, Data} -> read_all(F, [Data | Acc]);
        _ -> iolist_to_binary(lists:reverse(Acc))
    end.

write_stdout(<<>>) ->
    ok;
write_stdout(Out) ->
    case file:open("/dev/stdout", [append, raw, binary]) of
        {ok, F} ->
            _ = file:write(F, Out),
            _ = file:close(F),
            ok;
        _ ->
            ok
    end.
