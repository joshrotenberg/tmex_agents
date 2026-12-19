#!/usr/bin/env escript
%% tmex_agents hook client.
%%
%% Usage: hook_client.escript <bridge socket> <agent token> <hook event>
%%
%% Reads the hook payload from stdin and posts it, with TMUX_PANE, to the
%% agent's bridge over a Unix socket. Prints whatever the bridge answers
%% (hook output JSON, for example a PermissionRequest decision) and exits 0.
%% If the bridge cannot be reached it prints nothing and exits 0, so the CLI
%% carries on as if no hook were configured.
-mode(compile).

main([Sock, Token, Event]) ->
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    Payload = read_all([]),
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
                        {reply, Out} when is_binary(Out) -> io:put_chars(standard_io, Out);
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

read_all(Acc) ->
    case io:get_chars(standard_io, "", 65536) of
        eof -> iolist_to_binary(lists:reverse(Acc));
        {error, _} -> iolist_to_binary(lists:reverse(Acc));
        Data -> read_all([Data | Acc])
    end.
