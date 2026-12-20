#!/usr/bin/env escript
%%! +S 2:2 +SDcpu 2
main([]) -> main(["/app/lib/salix_verified_kernel"]);
main([AppDir]) ->
    true = code:add_patha(filename:join(AppDir, "ebin")),
    false = filelib:is_dir("/opt/elan"),
    [_ | _] = 'Elixir.SalixVerifiedKernel':protocol_atoms(),
    Parent = self(),
    [spawn(fun() ->
        [begin
            Payload = #{worker => Id, count => N, bytes => binary:copy(<<Id>>, 4096)},
            {ok, Payload} = 'Elixir.SalixVerifiedKernel':invoke(codec, roundtrip, Payload)
        end || N <- lists:seq(1, 100)],
        Parent ! done
    end) || Id <- lists:seq(1, 16)],
    [receive done -> ok after 30000 -> error(timeout) end || _ <- lists:seq(1, 16)],
    State = #{'__struct__' => 'Elixir.SalixAgent.InternalSession.State',
        status => active, activity_status => thinking, session_id => <<"s">>,
        async_tool_calls => #{<<"a">> => #{<<"status">> => <<"running">>}},
        last_seq => 0, async_results => [], async_result_refs => #{}},
    Event = #{<<"type">> => <<"async_tool_call_progress">>,
        <<"tool_call_id">> => <<"a">>, <<"progress">> => #{<<"percent">> => 50}},
    {ok, Resident, opened} = 'Elixir.SalixVerifiedKernel':invoke_session(nil, open, State),
    true = is_map(Resident),
    {ok, Pending, {observe, time, Token}} = 'Elixir.SalixVerifiedKernel':invoke_session(Resident, step, Event),
    {ok, Updated, {done}} = 'Elixir.SalixVerifiedKernel':invoke_session(Pending, resume, {Token, {ok, 123}}),
    {ok, _, Next} = 'Elixir.SalixVerifiedKernel':invoke_session(Updated, export, nil),
    #{async_tool_calls := #{<<"a">> := #{<<"updated_at">> := 123,
        <<"progress">> := #{<<"percent">> := 50}}}} = Next,
    Complete = #{<<"type">> => <<"async_tool_call_completed">>, <<"tool_call_id">> => <<"a">>},
    {ok, Completed, {done}} = 'Elixir.SalixVerifiedKernel':invoke_session(Updated, step, Complete),
    {ok, _, Settled} = 'Elixir.SalixVerifiedKernel':invoke_session(Completed, export, nil),
    #{async_tool_calls := Empty, last_seq := 1, async_result_refs := #{<<"a">> := 1}} = Settled,
    0 = map_size(Empty),
    {ok, Ignored, {done}} = 'Elixir.SalixVerifiedKernel':invoke_session(Completed, step, Event),
    {ok, _, Settled} = 'Elixir.SalixVerifiedKernel':invoke_session(Ignored, export, nil),
    Ref = make_ref(),
    {{retained, Ref}, accept_result} =
        'Elixir.SalixVerifiedKernel.AgentLoop':dependency_step({running, Ref}, {Ref, result}),
    io:format("Pure Elixir kernel: 1600 calls, Session and AgentLoop passed.~n").
