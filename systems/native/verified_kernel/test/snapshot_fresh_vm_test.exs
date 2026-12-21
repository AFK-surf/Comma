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
        rebase_archive_commit: :workflow_context,
        guidance_reason: :none,
        miniskills: [],
        repair_outcome: :terminal_reply_admission,
        provider_meta: :anthropic_thinking
      }
    }

    bytes = state |> SalixVerifiedKernel.Session.open() |> SalixVerifiedKernel.Session.persist()
    {output, exported} = run_fresh_vm_load(bytes)

    assert output == "OK\n"

    assert %{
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
               rebase_archive_commit: :workflow_context,
               guidance_reason: :none,
               miniskills: [],
               repair_outcome: :terminal_reply_admission,
               provider_meta: :anthropic_thinking
             }
           } = exported
  end

  test "Session.load/1 rejects snapshots with unknown non-kernel atoms in a fresh VM" do
    unique = System.unique_integer([:positive, :monotonic])
    unknown_atom = String.to_atom("unloaded_non_kernel_atom_#{unique}")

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
      archive_refs: %{conversation_id: unknown_atom}
    }

    bytes = state |> SalixVerifiedKernel.Session.open() |> SalixVerifiedKernel.Session.persist()
    {output, result} = run_fresh_vm_load(bytes)

    assert output == "ERROR\n"
    assert result == {:error, :invalid_snapshot}
  end

  defp run_fresh_vm_load(bytes) do
    unique = System.unique_integer([:positive, :monotonic])
    tmp_dir = Path.join(System.tmp_dir!(), "verified-kernel-fresh-vm-#{unique}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    snapshot_path = Path.join(tmp_dir, "snapshot.etf")
    out_path = Path.join(tmp_dir, "exported.etf")
    script_path = Path.join(tmp_dir, "load.escript")
    File.write!(snapshot_path, bytes)

    # Keep all tested atoms out of the escript source so the Erlang parser
    # cannot intern them before `Session.load/1` decodes the snapshot.
    File.write!(script_path, ~S"""
    #!/usr/bin/env escript
    main([EbinDir, SnapshotPath, OutPath]) ->
        true = code:add_patha(EbinDir),
        {ok, Bytes} = file:read_file(SnapshotPath),
        case 'Elixir.SalixVerifiedKernel.Session':load(Bytes) of
            {ok, Handle} ->
                Exported = 'Elixir.SalixVerifiedKernel.Session':export(Handle),
                ok = file:write_file(OutPath, erlang:term_to_binary(Exported)),
                io:format("OK~n");
            {error, Reason} ->
                ok = file:write_file(OutPath, erlang:term_to_binary({error, Reason})),
                io:format("ERROR~n")
        end.
    """)

    ebin_dir = SalixVerifiedKernel |> :code.which() |> to_string() |> Path.dirname()
    elixir_libs = :code.lib_dir(:elixir) |> Path.dirname() |> to_string()
    escript = System.find_executable("escript")
    assert is_binary(escript)

    {output, status} =
      System.cmd(escript, [script_path, ebin_dir, snapshot_path, out_path],
        env: [{"ERL_LIBS", elixir_libs}],
        stderr_to_stdout: true
      )

    assert status == 0, "fresh VM load failed (#{status}): #{output}"
    {output, out_path |> File.read!() |> :erlang.binary_to_term([:safe])}
  end
end
