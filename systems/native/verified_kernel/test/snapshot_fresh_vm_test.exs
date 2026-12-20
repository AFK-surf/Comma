defmodule SalixVerifiedKernel.SnapshotFreshVmTest do
  use ExUnit.Case, async: true

  test "Session.load/1 decodes previously unloaded kernel atoms safely in a fresh VM" do
    state = %{
      __struct__: SalixAgent.InternalSession.State,
      status: :active,
      activity_status: :thinking,
      agent_id: "agent_fresh_vm",
      session_id: "ses_fresh_vm",
      last_seq: 0,
      async_tool_calls: %{},
      async_results: [],
      async_result_refs: %{},
      archive_refs: %{
        conversation_id: "conv_1",
        inline_results: [:async_result, :identity_result],
        durable_fence: :fence_clean,
        fenced: false,
        guidance: :none,
        loops: [],
        bounds: %{},
        choice: :default,
        miniskills: []
      }
    }

    bytes = state |> SalixVerifiedKernel.Session.open() |> SalixVerifiedKernel.Session.persist()

    unique = System.unique_integer([:positive, :monotonic])
    tmp_dir = Path.join(System.tmp_dir!(), "verified-kernel-fresh-vm-#{unique}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    snapshot_path = Path.join(tmp_dir, "snapshot.etf")
    script_path = Path.join(tmp_dir, "load.escript")
    File.write!(snapshot_path, bytes)

    File.write!(script_path, ~S"""
    #!/usr/bin/env escript
    main([EbinDir, SnapshotPath]) ->
        true = code:add_patha(EbinDir),
        {ok, Bytes} = file:read_file(SnapshotPath),
        {ok, Handle} = 'Elixir.SalixVerifiedKernel.Session':load(Bytes),
        Exported = 'Elixir.SalixVerifiedKernel.Session':export(Handle),
        #{
          '__struct__' := 'Elixir.SalixAgent.InternalSession.State',
          archive_refs := #{
            conversation_id := <<"conv_1">>,
            inline_results := [async_result, identity_result],
            durable_fence := fence_clean,
            fenced := false,
            guidance := none,
            loops := [],
            bounds := #{},
            choice := default,
            miniskills := []
          }
        } = Exported,
        io:format("OK~n").
    """)

    ebin_dir = SalixVerifiedKernel |> :code.which() |> to_string() |> Path.dirname()
    elixir_libs = :code.lib_dir(:elixir) |> Path.dirname() |> to_string()
    escript = System.find_executable("escript")
    assert is_binary(escript)

    {output, status} =
      System.cmd(escript, [script_path, ebin_dir, snapshot_path],
        env: [{"ERL_LIBS", elixir_libs}],
        stderr_to_stdout: true
      )

    assert status == 0, "fresh VM load failed (#{status}): #{output}"
    assert output == "OK\n"
  end
end
