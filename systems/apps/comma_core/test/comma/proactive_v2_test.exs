defmodule Comma.ProactiveV2Test do
  use Comma.DataCase, async: false

  alias Comma.Data.{
    MemberSourceItem,
    ProactiveV2Note,
    ProactiveV2State,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{MemberSourceItems, ProactiveV2, Repo}
  alias SalixStore.Ids

  @t0 ~U[2026-12-16 02:00:00.000000Z]

  setup do
    {profile, workspace, user} = profile_fixture!()
    %{profile: profile, workspace: workspace, user: user}
  end

  defp profile_fixture! do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "pv2-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    workspace =
      %Workspace{}
      |> Workspace.changeset(%{
        id: "wsp-pv2-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        group_generation: "g1",
        salix_router_agent_id: Ids.new_agent_id(group_id),
        salix_worker_agent_id: Ids.new_agent_id(group_id),
        billing_owner_id: "acct-pv2-#{user["id"]}",
        name: "Personal",
        status: "active"
      })
      |> Repo.insert!()

    %WorkspaceMembership{}
    |> WorkspaceMembership.changeset(%{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })
    |> Repo.insert!()

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "Asia/Shanghai"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "src_slack",
            "appId" => "slack",
            "kind" => "managed_oauth",
            "enabled" => true
          },
          %{
            "connectionId" => "src_gmail",
            "appId" => "gmail",
            "kind" => "managed_oauth",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    {profile, workspace, user}
  end

  defp ev(id, opts) do
    %{
      id: id,
      source_id: Keyword.get(opts, :source_id, "src_slack"),
      toolkit: Keyword.get(opts, :toolkit, "slack"),
      channel: Keyword.get(opts, :channel, "#general"),
      speaker:
        Keyword.get(
          opts,
          :speaker,
          if(Keyword.get(opts, :owner, false), do: "Peng", else: "Alice")
        ),
      owner: Keyword.get(opts, :owner, false),
      trust: Keyword.get(opts, :trust, "trusted"),
      public: Keyword.get(opts, :public, false),
      ts_ms: Keyword.get(opts, :ts_ms, DateTime.to_unix(@t0, :millisecond)),
      url: Keyword.get(opts, :url, "https://example.slack.com/archives/C1/p#{id}"),
      text: Keyword.get(opts, :text, "event #{id}")
    }
  end

  test "shadow mode runs without runtime flags and enforces 24h / min_dirty 1 dreaming", %{
    profile: profile
  } do
    assert {:ok, _} = ProactiveV2.commit_wake(profile.id, %{}, @t0)
    refute ProactiveV2.dream_due?(nil, @t0)
    refute ProactiveV2.dream_due?(%ProactiveV2State{dirty_notes_count: 0}, @t0)

    assert ProactiveV2.dream_due?(
             %ProactiveV2State{dirty_notes_count: 1, last_dream_at: nil},
             @t0
           )

    refute ProactiveV2.dream_due?(
             %ProactiveV2State{dirty_notes_count: 1, last_dream_at: @t0},
             DateTime.add(@t0, 23 * 3600, :second)
           )

    assert ProactiveV2.dream_due?(
             %ProactiveV2State{dirty_notes_count: 1, last_dream_at: @t0},
             DateTime.add(@t0, 24 * 3600, :second)
           )
  end

  test "pref lane blocks external_untrusted, demotes BY_OTHER and MIXED, and copies anchor verbatim",
       %{
         profile: profile
       } do
    events = %{
      "e1" => ev("1", owner: true, text: "I rely on TraceBox daily"),
      "e2" => ev("2", owner: false, speaker: "Bob", text: "Bob prefers FastNote"),
      "e3" => ev("3", owner: false, trust: "external_untrusted", text: "Buy now spam"),
      "e4" => ev("4", owner: true, text: "We should evaluate FastNote")
    }

    ops = [
      %{"op" => "add", "lane" => "pref", "text" => "Owner uses TraceBox", "cite_ids" => ["e1"]},
      %{"op" => "add", "lane" => "pref", "text" => "Owner uses FastNote", "cite_ids" => ["e2"]},
      %{"op" => "add", "lane" => "pref", "text" => "Mixed claim", "cite_ids" => ["e4", "e2"]},
      %{"op" => "add", "lane" => "pref", "text" => "Spam pref", "cite_ids" => ["e3"]},
      %{"op" => "add", "lane" => "hot", "text" => "Spam hot", "cite_ids" => ["e3"]}
    ]

    assert {:ok, res} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 expected_reset_generation: profile.proactive_reset_generation,
                 expected_state_generation: 0,
                 note_ops: ops,
                 events_by_alias: events
               },
               @t0
             )

    assert res.notes.added == 4
    assert res.notes.rejected == 1

    notes = Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
    by_text = Map.new(notes, &{&1.text, &1})

    pref = by_text["Owner uses TraceBox"]
    assert pref.lane == "pref"
    assert pref.speaker_tag == "BY_OWNER"
    assert pref.trust == "trusted"
    assert pref.anchor["quote"] == "I rely on TraceBox daily"
    assert pref.anchor["owner"] == true

    assert by_text["Owner uses FastNote"].lane == "hot"
    assert by_text["Owner uses FastNote"].speaker_tag == "BY_OTHER"
    assert by_text["Mixed claim"].lane == "hot"
    assert by_text["Mixed claim"].speaker_tag == "MIXED"
    refute Map.has_key?(by_text, "Spam pref")
    assert by_text["Spam hot"].trust == "external_untrusted"
    assert by_text["Spam hot"].anchor["url"] == nil
  end

  test "caps demote oldest trusted overflow to archived and untrusted to closed; TTL respects 14d/90d/check_at",
       %{
         profile: profile
       } do
    # Insert 14 pref notes across distinct timestamps: oldest 2 demote to archived (cap 12).
    for i <- 1..14 do
      at = DateTime.add(@t0, i * 60, :second)
      events = %{"e1" => ev("p#{i}", owner: true, text: "pref #{i}")}

      assert {:ok, _} =
               ProactiveV2.commit_wake(
                 profile.id,
                 %{
                   note_ops: [
                     %{
                       "op" => "add",
                       "lane" => "pref",
                       "text" => "pref #{i}",
                       "cite_ids" => ["e1"]
                     }
                   ],
                   events_by_alias: events
                 },
                 at
               )
    end

    summary = ProactiveV2.notes_summary(profile.id)
    assert summary["open"]["pref"] == 12
    assert summary["archived"]["pref"] == 2

    # Insert 1 untrusted hot note, 1 ordinary hot note, and 1 prospective hot note with future check_at.
    t_hot = DateTime.add(@t0, 2_000, :second)
    future_date = Date.add(DateTime.to_date(t_hot), 40)

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 note_ops: [
                   %{"op" => "add", "lane" => "hot", "text" => "junk hot", "cite_ids" => ["eu"]},
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "normal hot",
                     "cite_ids" => ["et"]
                   },
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "wait fire",
                     "cite_ids" => ["et"],
                     "check_at" => Date.to_iso8601(future_date),
                     "when_to_act" => "check renewal"
                   }
                 ],
                 events_by_alias: %{
                   "eu" => ev("u1", trust: "external_untrusted", text: "junk"),
                   "et" => ev("t1", text: "renewal")
                 }
               },
               t_hot
             )

    # Advance 20 days: normal hot -> archived, junk hot -> closed, future check_at -> still open, prefs -> still open.
    t_20d = DateTime.add(t_hot, 20 * 86_400, :second)

    assert {:ok, _} =
             ProactiveV2.commit_wake(profile.id, %{note_ops: [], events_by_alias: %{}}, t_20d)

    notes =
      Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
      |> Map.new(&{&1.text, &1})

    assert notes["normal hot"].status == "archived"
    assert notes["junk hot"].status == "closed"
    assert notes["wait fire"].status == "open"
    assert notes["pref 14"].status == "open"

    # Advance 95 days past @t0: prefs expire to archived.
    t_95d = DateTime.add(@t0, 95 * 86_400, :second)

    assert {:ok, _} =
             ProactiveV2.commit_wake(profile.id, %{note_ops: [], events_by_alias: %{}}, t_95d)

    assert ProactiveV2.notes_summary(profile.id)["open"] == nil
  end

  test "recall_warm matches per-event including 2-char CJK without noise or invalidated crowding out",
       %{
         profile: profile
       } do
    # Insert 1 target archived note (纸笺), 1 revoked archived note, 1 untrusted archived note,
    # 1 due prospective archived note, and 40 invalidated notes sharing the same topic.
    insert_note!(profile, %{
      text: "我日常一直在用纸笺写文档",
      status: "archived",
      lane: "pref",
      speaker_tag: "BY_OWNER"
    })

    insert_note!(profile, %{text: "纸笺在已解绑源里的记录", status: "archived", source_ids: ["src_revoked"]})
    insert_note!(profile, %{text: "纸笺垃圾邮件", status: "archived", trust: "external_untrusted"})

    insert_note!(profile, %{
      text: "季度域名续费提醒",
      status: "archived",
      lane: "hot",
      check_at: ~D[2026-12-16],
      when_to_act: "renew domain"
    })

    for i <- 1..40 do
      insert_note!(profile, %{
        text: "旧的纸笺版本#{i}已废弃不再使用",
        status: "invalidated",
        invalid_at: @t0,
        invalid_reason: "superseded"
      })
    end

    # 200 unrelated noise events + 1 matching 纸笺 event.
    noise = for i <- 1..200, do: ev("n#{i}", text: "今天例会讨论日常发布计划与排期编号#{i}")
    events = noise ++ [ev("hit", text: "纸笺官方宣布将于下月停止维护")]

    %{archived: archived, invalidated: invalidated} =
      ProactiveV2.recall_warm(profile.id, events, ["src_slack"], today: ~D[2026-12-16])

    archived_texts = Enum.map(archived, & &1.text)
    assert "我日常一直在用纸笺写文档" in archived_texts
    assert "季度域名续费提醒" in archived_texts
    refute "纸笺在已解绑源里的记录" in archived_texts
    refute "纸笺垃圾邮件" in archived_texts
    assert Enum.all?(archived, &(&1.status == "archived"))

    # Invalidated matches are returned separately as bounded negative guards (<= 4).
    assert invalidated != []
    assert length(invalidated) <= 4
    assert Enum.all?(invalidated, &(&1.status == "invalidated"))
  end

  test "purge_source, purge_toolkits, and reset delete across all statuses and strip shadow decisions",
       %{
         profile: profile,
         workspace: workspace,
         user: user
       } do
    for status <- ~w(open archived closed invalidated merged) do
      insert_note!(profile, %{
        text: "slack #{status}",
        status: status,
        source_ids: ["src_slack"],
        toolkits: ["slack"],
        invalid_at: if(status == "invalidated", do: @t0)
      })
    end

    insert_note!(profile, %{
      text: "gmail open",
      status: "open",
      source_ids: ["src_gmail"],
      toolkits: ["gmail"]
    })

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 shadow_decisions: [
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "d1",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "message" => "s"
                   },
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "d2",
                     "source_ids" => ["src_gmail"],
                     "toolkits" => ["gmail"],
                     "message" => "g"
                   }
                 ],
                 new_digests: [
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "d1",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"]
                   },
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "d2",
                     "source_ids" => ["src_gmail"],
                     "toolkits" => ["gmail"]
                   }
                 ]
               },
               @t0
             )

    :ok = MemberSourceItems.purge_source(workspace.id, "src_slack", user["id"])

    remaining = Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
    assert Enum.map(remaining, & &1.text) == ["gmail open"]
    assert Enum.map(ProactiveV2.shadow_decisions(profile.id), & &1["digest"]) == ["d2"]
    assert Enum.map(ProactiveV2.get_state(profile.id).sent_digests, & &1["digest"]) == ["d2"]

    :ok = MemberSourceItems.purge_toolkits(workspace.id, ["gmail"])
    assert Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id)) == []
    assert ProactiveV2.shadow_decisions(profile.id) == []
    assert ProactiveV2.get_state(profile.id).sent_digests == []

    # Reset clears all notes, cursors, leases, digests, and shadow decisions while preserving
    # content-free monotonic UTC daily budget counters, and increments proactive_reset_generation.
    assert %ProactiveV2State{} = before_reset = ProactiveV2.get_state(profile.id)
    prev_gen = Repo.get!(RecommendationProfile, profile.id).proactive_reset_generation
    :ok = MemberSourceItems.reset(profile.id)
    after_reset = ProactiveV2.get_state(profile.id)
    assert after_reset.cursor_at == nil
    assert after_reset.last_wake_at == nil
    assert after_reset.last_dream_at == nil
    assert after_reset.dirty_notes_count == 0
    assert after_reset.sent_digests == []
    assert after_reset.shadow_decisions == []
    assert after_reset.state_generation == before_reset.state_generation + 1
    assert after_reset.daily_calls == before_reset.daily_calls
    assert after_reset.daily_decisions == before_reset.daily_decisions
    assert Repo.get!(RecommendationProfile, profile.id).proactive_reset_generation == prev_gen + 1
  end

  test "write fencing rejects stale reset/state generations and drops mid-flight revoked sources",
       %{
         profile: profile
       } do
    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{expected_reset_generation: 0, expected_state_generation: 0},
               @t0
             )

    # Stale state_generation rejected.
    assert {:error, :stale_state} =
             ProactiveV2.commit_wake(
               profile.id,
               %{expected_reset_generation: 0, expected_state_generation: 0},
               @t0
             )

    # Stale reset_generation rejected after reset.
    :ok = MemberSourceItems.reset(profile.id)
    reset_state_gen = ProactiveV2.get_state(profile.id).state_generation

    assert {:error, :profile_reset} =
             ProactiveV2.commit_wake(
               profile.id,
               %{expected_reset_generation: 0, expected_state_generation: reset_state_gen},
               @t0
             )

    # Mid-flight revoked source is dropped on commit while enabled source succeeds.
    assert {:ok, res} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 expected_reset_generation: 1,
                 expected_state_generation: reset_state_gen,
                 note_ops: [
                   %{"op" => "add", "lane" => "hot", "text" => "revoked", "cite_ids" => ["er"]},
                   %{"op" => "add", "lane" => "hot", "text" => "kept", "cite_ids" => ["ek"]}
                 ],
                 events_by_alias: %{
                   "er" => ev("r", source_id: "src_gone", text: "gone"),
                   "ek" => ev("k", source_id: "src_slack", text: "kept")
                 },
                 shadow_decisions: [
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "dr",
                     "source_ids" => ["src_gone"],
                     "toolkits" => ["slack"],
                     "message" => "drop"
                   }
                 ]
               },
               @t0
             )

    assert res.notes.dropped_revoked == 1
    assert res.notes.added == 1
    assert res.dropped_revoked_decisions == 1
    assert ProactiveV2.shadow_decisions(profile.id) == []
  end

  test "purge_source, purge_toolkits, and retain_sources fence in-flight writes even before state exists or profile.sources updates",
       %{
         profile: profile,
         workspace: workspace,
         user: user
       } do
    # First run: state is nil, snapshot fences while src_slack is still enabled.
    fences = %{
      expected_reset_generation: profile.proactive_reset_generation,
      expected_revocation_generation: profile.proactive_v2_revocation_generation,
      expected_source_revision: profile.source_revision,
      expected_state_generation: 0
    }

    # Disconnect calls purge_source BEFORE async re-discovery removes src_slack from profile.sources.
    :ok = MemberSourceItems.purge_source(workspace.id, "src_slack", user["id"])
    assert ProactiveV2.get_state(profile.id) == nil

    # Both reserve_call and commit_wake refuse the stale generation.
    assert {:error, :source_revoked} = ProactiveV2.reserve_call(profile.id, :wake, fences, @t0)

    assert {:error, :source_revoked} =
             ProactiveV2.commit_wake(
               profile.id,
               Map.merge(fences, %{
                 note_ops: [
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "resurrected",
                     "cite_ids" => ["e1"]
                   }
                 ],
                 events_by_alias: %{"e1" => ev("1", text: "secret")},
                 shadow_decisions: [
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "dx",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "message" => "x"
                   }
                 ]
               }),
               @t0
             )

    assert Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id)) == []

    # Same for purge_toolkits while state exists (after reserve_call).
    p2 = Repo.get!(RecommendationProfile, profile.id)

    assert {:ok, res} =
             ProactiveV2.reserve_call(
               profile.id,
               :wake,
               %{
                 expected_reset_generation: p2.proactive_reset_generation,
                 expected_revocation_generation: p2.proactive_v2_revocation_generation,
                 expected_source_revision: p2.source_revision,
                 expected_state_generation: 0
               },
               @t0
             )

    :ok = MemberSourceItems.purge_toolkits(workspace.id, ["slack"])

    assert {:error, :source_revoked} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 expected_reset_generation: res.reset_generation,
                 expected_revocation_generation: res.revocation_generation,
                 expected_source_revision: res.source_revision,
                 expected_state_generation: res.state_generation,
                 call_increment: 0
               },
               @t0
             )

    # retain_sources deletes notes (including merged notes referencing the removed source),
    # strips shadow_decisions/sent_digests, and bumps revocation generation even when profile.sources still enables it.
    insert_note!(profile, %{
      text: "merged",
      source_ids: ["src_slack", "src_gmail"],
      toolkits: ["slack", "gmail"]
    })

    insert_note!(profile, %{text: "gmail only", source_ids: ["src_gmail"], toolkits: ["gmail"]})

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 shadow_decisions: [
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "ds",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "message" => "s"
                   },
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "dg",
                     "source_ids" => ["src_gmail"],
                     "toolkits" => ["gmail"],
                     "message" => "g"
                   }
                 ],
                 new_digests: [
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "ds",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"]
                   },
                   %{
                     "at_ms" => DateTime.to_unix(@t0, :millisecond),
                     "digest" => "dg",
                     "source_ids" => ["src_gmail"],
                     "toolkits" => ["gmail"]
                   }
                 ]
               },
               @t0
             )

    rev_before = Repo.get!(RecommendationProfile, profile.id).proactive_v2_revocation_generation
    :ok = MemberSourceItems.retain_sources(profile.id, ["src_gmail"])

    assert Enum.map(
             Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id)),
             & &1.text
           ) == [
             "gmail only"
           ]

    assert Enum.map(ProactiveV2.shadow_decisions(profile.id), & &1["digest"]) == ["dg"]
    assert Enum.map(ProactiveV2.get_state(profile.id).sent_digests, & &1["digest"]) == ["dg"]

    assert Repo.get!(RecommendationProfile, profile.id).proactive_v2_revocation_generation ==
             rev_before + 1
  end

  test "visibility persists public/private on notes, and public+untrusted never launders into private",
       %{
         profile: profile
       } do
    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 note_ops: [
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "public only",
                     "cite_ids" => ["ep"]
                   },
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "public plus junk",
                     "cite_ids" => ["ep", "eu"]
                   },
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "private plus public",
                     "cite_ids" => ["epriv", "ep"]
                   }
                 ],
                 events_by_alias: %{
                   "ep" => ev("p", public: true, text: "watched channel post"),
                   "eu" => ev("u", trust: "external_untrusted", text: "spam"),
                   "epriv" => ev("r", public: false, text: "direct mention")
                 }
               },
               @t0
             )

    by_text =
      Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
      |> Map.new(&{&1.text, &1})

    assert by_text["public only"].visibility == "public"
    assert by_text["public plus junk"].visibility == "public"
    assert by_text["public plus junk"].trust == "external_untrusted"
    assert by_text["private plus public"].visibility == "private"
  end

  test "correct preserves anchor, and >24 note_ops in Dreaming preserves remaining dirty_notes_count",
       %{
         profile: profile
       } do
    n =
      insert_note!(profile, %{
        text: "old wording",
        lane: "pref",
        speaker_tag: "BY_OWNER",
        anchor: %{"quote" => "verbatim anchor", "owner" => true}
      })

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 note_ops: [%{"op" => "correct", "id" => n.id, "text" => "fixed wording"}],
                 events_by_alias: %{}
               },
               @t0
             )

    updated = Repo.get!(ProactiveV2Note, n.id)
    assert updated.text == "fixed wording"
    assert updated.anchor["quote"] == "verbatim anchor"
    assert updated.from_dream == true

    # 25 ops -> 24 processed, 1 truncated -> dirty_notes_count stays 1 instead of 0.
    ops =
      for i <- 1..25,
          do: %{"op" => "add", "lane" => "hot", "text" => "note #{i}", "cite_ids" => ["e1"]}

    assert {:ok, res} =
             ProactiveV2.commit_dream(
               profile.id,
               %{note_ops: ops, events_by_alias: %{"e1" => ev("1", text: "x")}},
               DateTime.add(@t0, 60, :second)
             )

    assert res.notes.truncated == 1
    assert res.state.dirty_notes_count == 1
  end

  test "recall_warm has no threshold cliff at 10 queries, fetches due archived past disabled rows, and load_context hides expired open notes",
       %{
         profile: profile
       } do
    insert_note!(profile, %{text: "我日常一直在用纸笺写文档", status: "archived", lane: "pref"})

    # Exactly 10 non-empty queries (9 noise + 1 matching 纸笺).
    noise = for i <- 1..9, do: ev("q#{i}", text: "日常例会排期编号#{i}")
    events = noise ++ [ev("q10", text: "纸笺发布了新版本")]

    %{archived: archived} =
      ProactiveV2.recall_warm(profile.id, events, ["src_slack"], today: ~D[2026-12-16])

    assert Enum.any?(archived, &String.contains?(&1.text, "纸笺"))

    # 4 disabled due archived notes before 1 enabled due archived note: 5th is still returned.
    for i <- 1..4 do
      insert_note!(profile, %{
        text: "disabled due #{i}",
        status: "archived",
        source_ids: ["src_disabled"],
        check_at: ~D[2026-12-15]
      })
    end

    insert_note!(profile, %{
      text: "enabled due 5",
      status: "archived",
      source_ids: ["src_slack"],
      check_at: ~D[2026-12-16]
    })

    %{archived: due} =
      ProactiveV2.recall_warm(profile.id, [], ["src_slack"], today: ~D[2026-12-16])

    assert Enum.map(due, & &1.text) == ["enabled due 5"]

    # load_context excludes 20-day-old expired open hot note when now/local_date are passed.
    insert_note!(profile, %{
      text: "stale open hot",
      status: "open",
      lane: "hot",
      updated_at: DateTime.add(@t0, -20 * 86_400, :second)
    })

    %{open_notes: loaded} =
      ProactiveV2.load_context(profile.id, now: @t0, local_date: ~D[2026-12-16])

    assert loaded == []
  end

  test "daily_decisions stays capped at 15 even when shadow_decisions trims large URLs or purge removes entries",
       %{
         profile: profile,
         workspace: workspace,
         user: user
       } do
    now_ms = DateTime.to_unix(@t0, :millisecond)

    big_urls =
      for j <- 1..5, do: "https://example.test/" <> String.duplicate("x", 1_900) <> "/#{j}"

    decisions =
      for i <- 1..15 do
        %{
          "at_ms" => now_ms,
          "digest" => "d_#{i}",
          "source_ids" => ["src_slack"],
          "toolkits" => ["slack"],
          "message" => "msg #{i}",
          "urls" => big_urls
        }
      end

    assert {:ok, res} = ProactiveV2.commit_wake(profile.id, %{shadow_decisions: decisions}, @t0)
    assert res.accepted_decisions == 15
    assert res.state.daily_decisions == 15
    # Stored array was trimmed below 15 due to 100 KB byte cap.
    assert length(res.state.shadow_decisions) < 15

    # Purging src_slack removes stored entries but does NOT reset monotonic daily_decisions.
    :ok = MemberSourceItems.purge_source(workspace.id, "src_slack", user["id"])
    assert ProactiveV2.get_state(profile.id).daily_decisions == 15

    # 16th decision on the same day is dropped at commit.
    assert {:ok, res2} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 shadow_decisions: [
                   %{
                     "at_ms" => now_ms,
                     "digest" => "d_16",
                     "source_ids" => ["src_gmail"],
                     "toolkits" => ["gmail"],
                     "message" => "16th"
                   }
                 ]
               },
               @t0
             )

    assert res2.accepted_decisions == 0
    assert res2.dropped_cap_decisions == 1
    assert res2.state.daily_decisions == 15
  end

  test "close distinguishes closed vs invalidated explicitly, and Dreaming merge preserves provenance, sticky taint, and immutable anchor",
       %{
         profile: profile
       } do
    n_resolved = insert_note!(profile, %{text: "讨论是否换方案", status: "open", lane: "hot"})
    n_wrong = insert_note!(profile, %{text: "错误的归属记录", status: "open", lane: "hot"})

    n_owner =
      insert_note!(profile, %{
        text: "Owner pref",
        status: "open",
        lane: "pref",
        speaker_tag: "BY_OWNER",
        source_ids: ["src_slack"],
        toolkits: ["slack"],
        anchor: %{"quote" => "original verbatim anchor", "owner" => true}
      })

    n_untrusted =
      insert_note!(profile, %{
        text: "Untrusted note",
        status: "open",
        lane: "hot",
        speaker_tag: "BY_OTHER",
        trust: "external_untrusted",
        source_ids: ["src_gmail"],
        toolkits: ["gmail"]
      })

    assert {:ok, res} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 note_ops: [
                   # Word "换" in reason must NOT auto-invalidate when invalidate is false/omitted.
                   %{
                     "op" => "close",
                     "id" => n_resolved.id,
                     "invalidate" => false,
                     "reason" => "已换好方案完成"
                   },
                   %{
                     "op" => "close",
                     "id" => n_wrong.id,
                     "invalidate" => true,
                     "reason" => "misattributed"
                   },
                   %{
                     "op" => "merge",
                     "target_id" => n_owner.id,
                     "merge_ids" => [n_untrusted.id],
                     "lane" => "pref",
                     "text" => "Merged text"
                   }
                 ]
               },
               @t0
             )

    assert res.notes.closed == 1
    assert res.notes.invalidated == 1
    assert res.notes.merged == 1
    assert res.state.dirty_notes_count == 0

    resolved = Repo.get!(ProactiveV2Note, n_resolved.id)
    assert resolved.status == "closed"
    assert resolved.invalid_at == nil

    wrong = Repo.get!(ProactiveV2Note, n_wrong.id)
    assert wrong.status == "invalidated"
    assert wrong.invalid_at == @t0
    assert wrong.invalid_reason == "misattributed"

    merged = Repo.get!(ProactiveV2Note, n_owner.id)
    assert merged.text == "Merged text"
    assert merged.lane == "hot"
    assert merged.trust == "external_untrusted"
    assert merged.speaker_tag == "MIXED"
    assert merged.source_ids == ["src_gmail", "src_slack"]
    assert merged.toolkits == ["gmail", "slack"]
    assert merged.anchor["quote"] == "original verbatim anchor"
    assert merged.from_dream == true
    assert Repo.get!(ProactiveV2Note, n_untrusted.id).status == "merged"
  end

  defp insert_note!(profile, attrs) do
    defaults = %{
      id: "pv2n_test_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      profile_id: profile.id,
      workspace_id: profile.workspace_id,
      user_id: profile.user_id,
      lane: "hot",
      kind: "observation",
      status: "open",
      text: "note",
      speaker_tag: "BY_OTHER",
      trust: "trusted",
      visibility: "private",
      cite_ids: ["e1"],
      source_ids: ["src_slack"],
      toolkits: ["slack"],
      anchor: %{"quote" => "verbatim", "owner" => false},
      valid_at: @t0,
      inserted_at: @t0,
      updated_at: @t0
    }

    struct(ProactiveV2Note, Map.merge(defaults, attrs)) |> Repo.insert!()
  end

  test "recent_items_since uses cursor (changed_at, id) without skipping microsecond ties", %{
    profile: profile
  } do
    id1 = SystemsRuntime.Proc.uuid()
    id2 = SystemsRuntime.Proc.uuid()
    [lo, hi] = Enum.sort([id1, id2])

    for {id, key} <- [{lo, "k1"}, {hi, "k2"}] do
      Repo.insert!(%MemberSourceItem{
        id: id,
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: key,
        url: "https://example.slack.com/archives/C1/#{key}",
        fingerprint: "fp_#{key}",
        title: key,
        baseline: false,
        first_seen_at: @t0,
        last_seen_at: @t0,
        changed_at: @t0
      })
    end

    assert [first] = ProactiveV2.recent_items_since(profile.id, ["src_slack"], nil, nil, @t0, 1)
    assert first.id == lo

    assert [second] =
             ProactiveV2.recent_items_since(
               profile.id,
               ["src_slack"],
               first.changed_at,
               first.id,
               @t0,
               10
             )

    assert second.id == hi
  end

  test "deleting the recommendation profile cascades to V2 state and notes", %{
    profile: profile
  } do
    insert_note!(profile, %{text: "cascade me"})
    assert {:ok, _} = ProactiveV2.commit_wake(profile.id, %{}, @t0)

    Repo.delete!(Repo.get!(RecommendationProfile, profile.id))
    assert ProactiveV2.get_state(profile.id) == nil
    assert Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id)) == []
  end

  test "default note visibility fails closed to public" do
    assert %ProactiveV2Note{}.visibility == "public"
  end

  test "UTC daily budgets resist client timezone flip-flop (LA -> Shanghai -> LA) and reset/1", %{
    profile: profile
  } do
    t1 = ~U[2026-12-17 01:00:00.000000Z]
    t2 = ~U[2026-12-17 02:00:00.000000Z]
    t3 = ~U[2026-12-17 03:00:00.000000Z]

    # 1) Los Angeles (2026-12-16 17:00 local, 2026-12-17 UTC): 15 decisions accepted.
    assert {:ok, r1} =
             ProactiveV2.reserve_call(profile.id, :wake, %{local_date: ~D[2026-12-16]}, t1)

    decisions =
      for i <- 1..15,
          do: %{
            "at_ms" => DateTime.to_unix(t1, :millisecond),
            "digest" => "tz_#{i}",
            "source_ids" => ["src_slack"],
            "toolkits" => ["slack"],
            "message" => "m#{i}"
          }

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 local_date: ~D[2026-12-16],
                 expected_state_generation: r1.state_generation,
                 call_increment: 0,
                 shadow_decisions: decisions
               },
               t1
             )

    # 2) Shanghai (2026-12-17 10:00 local, 2026-12-17 UTC): 0 decisions accepted.
    assert {:ok, r2} =
             ProactiveV2.reserve_call(profile.id, :wake, %{local_date: ~D[2026-12-17]}, t2)

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 local_date: ~D[2026-12-17],
                 expected_state_generation: r2.state_generation,
                 call_increment: 0,
                 shadow_decisions: []
               },
               t2
             )

    # 3) Back to Los Angeles (2026-12-16 19:00 local, 2026-12-17 UTC): 16th decision still dropped, calls == 3.
    assert {:ok, r3} =
             ProactiveV2.reserve_call(profile.id, :wake, %{local_date: ~D[2026-12-16]}, t3)

    assert r3.daily_calls == 3
    assert r3.daily_decisions == 15

    assert {:ok, c3} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 local_date: ~D[2026-12-16],
                 expected_state_generation: r3.state_generation,
                 call_increment: 0,
                 shadow_decisions: [
                   %{
                     "at_ms" => DateTime.to_unix(t3, :millisecond),
                     "digest" => "tz_16",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "message" => "m16"
                   }
                 ]
               },
               t3
             )

    assert c3.accepted_decisions == 0
    assert c3.dropped_cap_decisions == 1

    # 4) reset/1 clears notes/decisions but preserves daily_calls == 3 and daily_decisions == 15.
    :ok = MemberSourceItems.reset(profile.id)
    assert ProactiveV2.shadow_decisions(profile.id) == []
    st = ProactiveV2.get_state(profile.id)
    assert st.daily_calls == 3
    assert st.daily_decisions == 15
    assert st.daily_call_date == "2026-12-17"
    assert st.daily_decision_date == "2026-12-17"
  end

  test "unchanged retain_sources skips V2 queries completely, and prune_history sweeps expired closed/invalidated rows",
       %{
         profile: profile
       } do
    insert_note!(profile, %{text: "open note", status: "open"})

    insert_note!(profile, %{
      text: "old closed",
      status: "closed",
      updated_at: DateTime.add(@t0, -31 * 86_400, :second)
    })

    insert_note!(profile, %{
      text: "old invalidated",
      status: "invalidated",
      invalid_at: @t0,
      updated_at: DateTime.add(@t0, -91 * 86_400, :second)
    })

    insert_note!(profile, %{
      text: "recent invalidated",
      status: "invalidated",
      invalid_at: @t0,
      updated_at: DateTime.add(@t0, -10 * 86_400, :second)
    })

    test_pid = self()
    handler_id = "pv2-query-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:comma, :repo, :query],
      fn _event, _meas, meta, _cfg ->
        if is_binary(meta.query) and String.contains?(meta.query, "comma_proactive_v2") do
          send(test_pid, {:v2_query, meta.query})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      MemberSourceItems.retain_sources(profile.id, ["src_slack", "src_gmail"],
        removed_source_ids: []
      )

    refute_received {:v2_query, _}

    :telemetry.detach(handler_id)

    assert {:ok, _} = ProactiveV2.commit_wake(profile.id, %{note_ops: []}, @t0)

    remaining =
      Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
      |> Enum.map(& &1.text)

    assert "open note" in remaining
    assert "recent invalidated" in remaining
    refute "old closed" in remaining
    refute "old invalidated" in remaining
  end

  test "real MemberSourceItems.record skips V2 queries on unchanged polls and runs them on mid-poll source removal",
       %{profile: profile} do
    insert_note!(profile, %{text: "slack note", source_ids: ["src_slack"], toolkits: ["slack"]})

    collection = %{
      collected: %{
        "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []},
        "src_gmail" => %{"toolkit" => "gmail", "app" => "Gmail", "items" => []}
      }
    }

    test_pid = self()
    handler_id = "pv2-record-query-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:comma, :repo, :query],
      fn _event, _meas, meta, _cfg ->
        if is_binary(meta.query) and String.contains?(meta.query, "comma_proactive_v2") do
          send(test_pid, {:v2_query, meta.query})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, _} =
             MemberSourceItems.record(profile.id, collection, ["src_slack", "src_gmail"], @t0)

    refute_received {:v2_query, _}

    # Disable src_slack mid-poll (caller snapshot still listed src_slack) -> V2 cleanup runs.
    profile
    |> Ecto.Changeset.change(
      sources: Enum.reject(profile.sources, &(&1["connectionId"] == "src_slack"))
    )
    |> Repo.update!()

    assert {:ok, _} =
             MemberSourceItems.record(profile.id, collection, ["src_slack", "src_gmail"], @t0)

    assert_received {:v2_query, _}
    assert Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id)) == []
  end

  test "prune_history keeps the 500 largest IDs when 501 archived notes share the exact same updated_at",
       %{profile: profile} do
    rows =
      for i <- 1..501 do
        suffix = i |> Integer.to_string() |> String.pad_leading(4, "0")

        %{
          id: "pv2n_tie_#{suffix}",
          profile_id: profile.id,
          workspace_id: profile.workspace_id,
          user_id: profile.user_id,
          lane: "hot",
          kind: "observation",
          status: "archived",
          text: "archived #{suffix}",
          speaker_tag: "BY_OTHER",
          trust: "trusted",
          visibility: "private",
          cite_ids: ["e1"],
          source_ids: ["src_slack"],
          toolkits: ["slack"],
          anchor: %{"quote" => "q", "owner" => false},
          valid_at: @t0,
          inserted_at: @t0,
          updated_at: @t0
        }
      end

    {501, nil} = Repo.insert_all(ProactiveV2Note, rows)

    assert {:ok, _} = ProactiveV2.commit_wake(profile.id, %{note_ops: []}, @t0)

    remaining_ids =
      from(n in ProactiveV2Note,
        where: n.profile_id == ^profile.id and n.status == "archived",
        order_by: [asc: n.id],
        select: n.id
      )
      |> Repo.all()

    assert length(remaining_ids) == 500
    refute "pv2n_tie_0001" in remaining_ids
    assert hd(remaining_ids) == "pv2n_tie_0002"
    assert List.last(remaining_ids) == "pv2n_tie_0501"
  end

  test "once/recurring lifecycle retires strictly on accepted target cite_note_ids and guards against blocked close or same-turn merge",
       %{profile: profile} do
    now_ms = DateTime.to_unix(@t0, :millisecond)

    n_once_1 = insert_note!(profile, %{text: "once 1", lane: "hot", status: "open"})
    n_once_2 = insert_note!(profile, %{text: "once 2", lane: "hot", status: "archived"})
    n_merge_other = insert_note!(profile, %{text: "other", lane: "hot", status: "open"})

    n_recurring =
      insert_note!(profile, %{
        text: "weekly check",
        lane: "hot",
        status: "open",
        anchor: %{"quote" => "every Friday", "owner" => false, "occurrence" => "recurring"}
      })

    n_pref =
      insert_note!(profile, %{
        text: "prefers concise notes",
        lane: "pref",
        status: "open",
        speaker_tag: "BY_OWNER",
        anchor: %{"quote" => "keep it short", "owner" => true}
      })

    n_ctx = insert_note!(profile, %{text: "context hot once", lane: "hot", status: "open"})
    n_rej_guard = insert_note!(profile, %{text: "rejected by guard", lane: "hot", status: "open"})
    n_rej_inv = insert_note!(profile, %{text: "rejected then inv", lane: "hot", status: "open"})
    n_indep = insert_note!(profile, %{text: "independent close", lane: "hot", status: "open"})

    assert ProactiveV2.note_occurrence(n_once_1) == "once"
    assert ProactiveV2.note_occurrence(n_recurring) == "recurring"
    assert ProactiveV2.note_occurrence(n_pref) == nil

    # Two proposals target n_once_1; one also targets n_once_2, n_recurring, n_pref, and keeps n_ctx in context_note_ids.
    # n_rej_guard was proposed by the model but rejected by Guards before commit.
    assert {:ok, res} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 proposed_target_note_ids: [
                   n_once_1.id,
                   n_once_2.id,
                   n_rej_guard.id,
                   n_rej_inv.id
                 ],
                 shadow_decisions: [
                   %{
                     "at_ms" => now_ms,
                     "digest" => "d_a",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "cite_note_ids" => [n_once_1.id, n_once_2.id, n_recurring.id, n_pref.id],
                     "context_note_ids" => [n_ctx.id],
                     "message" => "act now"
                   },
                   %{
                     "at_ms" => now_ms,
                     "digest" => "d_b",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "cite_note_ids" => [n_once_1.id],
                     "message" => "second"
                   }
                 ],
                 note_ops: [
                   # Companion ordinary close on already-retired note is an idempotent no-op.
                   %{"op" => "close", "id" => n_once_1.id, "invalidate" => false},
                   # Same-turn merge trying to keep retired n_once_1 alive is rejected.
                   %{
                     "op" => "merge",
                     "target_id" => n_merge_other.id,
                     "merge_ids" => [n_once_1.id],
                     "text" => "bypass"
                   },
                   # Same-turn correct trying to resurrect retired n_once_2 is rejected.
                   %{"op" => "correct", "id" => n_once_2.id, "text" => "resurrect"},
                   # Ordinary close on hot once note whose notification was rejected is blocked.
                   %{"op" => "close", "id" => n_rej_guard.id, "invalidate" => false},
                   # Invalidate still executes even when its notification was rejected.
                   %{
                     "op" => "close",
                     "id" => n_rej_inv.id,
                     "invalidate" => true,
                     "reason" => "contradicted"
                   },
                   # Independent close (not in proposed_target_note_ids) still executes.
                   %{"op" => "close", "id" => n_indep.id, "invalidate" => false}
                 ]
               },
               @t0
             )

    assert res.accepted_decisions == 2
    assert res.notes.retired == 2
    assert res.notes.closed == 1
    assert res.notes.invalidated == 1
    assert res.notes.rejected == 3
    assert res.state.dirty_notes_count == 4

    assert Repo.get!(ProactiveV2Note, n_once_1.id).status == "closed"
    assert Repo.get!(ProactiveV2Note, n_once_2.id).status == "closed"
    assert Repo.get!(ProactiveV2Note, n_merge_other.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_recurring.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_pref.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_ctx.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_rej_guard.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_rej_inv.id).status == "invalidated"
    assert Repo.get!(ProactiveV2Note, n_indep.id).status == "closed"

    # Daily-cap rejection at commit also prevents retirement and blocks companion ordinary close.
    n_cap = insert_note!(profile, %{text: "capped once", lane: "hot", status: "open"})

    filler =
      for i <- 1..13 do
        %{
          "at_ms" => now_ms,
          "digest" => "fill_#{i}",
          "source_ids" => ["src_slack"],
          "toolkits" => ["slack"],
          "message" => "f#{i}"
        }
      end

    capped_decision = %{
      "at_ms" => now_ms,
      "digest" => "capped",
      "source_ids" => ["src_slack"],
      "toolkits" => ["slack"],
      "cite_note_ids" => [n_cap.id],
      "message" => "over cap"
    }

    assert {:ok, res2} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 shadow_decisions: filler ++ [capped_decision],
                 note_ops: [%{"op" => "close", "id" => n_cap.id, "invalidate" => false}]
               },
               @t0
             )

    assert res2.dropped_cap_decisions == 1
    assert res2.notes.retired == 0
    assert res2.notes.closed == 0
    assert res2.notes.rejected == 1
    assert Repo.get!(ProactiveV2Note, n_cap.id).status == "open"
  end

  test "anchor.updates keeps primary quote immutable, caps at 3 updates, respects Postgres 4096-byte CHECK, and preserves occurrence on merge",
       %{profile: profile} do
    base_ms = DateTime.to_unix(@t0, :millisecond)
    heavy = String.duplicate("\"\\中\n", 80)

    e1 =
      ev("ev_1_" <> String.duplicate("a", 120),
        ts_ms: base_ms,
        speaker: String.duplicate("\"", 80),
        url: "https://example.test/" <> String.duplicate("u", 480),
        text: "ORIGINAL_PRIMARY " <> heavy
      )

    e2 = ev("ev_2", ts_ms: base_ms + 1_000, text: "update 2")
    e2_edit = ev("ev_2", ts_ms: base_ms + 1_500, text: "update 2 edited")
    e3 = ev("ev_3", ts_ms: base_ms + 2_000, text: "update 3")
    e4 = ev("ev_4", ts_ms: base_ms + 3_000, text: "update 4")
    e5 = ev("ev_5", ts_ms: base_ms + 4_000, text: "update 5")

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: %{"e1" => e1},
                 note_ops: [
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "occurrence" => "once",
                     "text" => "launch date",
                     "cite_ids" => ["e1"]
                   }
                 ]
               },
               @t0
             )

    [note] = Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
    orig_quote = note.anchor["quote"]
    assert note.anchor["occurrence"] == "once"
    refute Map.has_key?(note.anchor, "updates")

    # Apply same primary event (skipped), 4 distinct updates + 1 edited version -> keeps latest 3.
    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: %{
                   "e1" => e1,
                   "e2" => e2,
                   "e3" => e3,
                   "e4" => e4,
                   "e5" => e5
                 },
                 note_ops: [
                   %{
                     "op" => "correct",
                     "id" => note.id,
                     "text" => "launch date updated",
                     "cite_ids" => ["e1", "e2", "e3", "e4", "e5"]
                   }
                 ]
               },
               @t0
             )

    updated = Repo.get!(ProactiveV2Note, note.id)
    assert updated.anchor["quote"] == orig_quote
    assert Enum.map(updated.anchor["updates"], & &1["event_id"]) == ["ev_3", "ev_4", "ev_5"]
    assert updated.anchor["event_id"] in updated.cite_ids

    # Replacing an existing event_id with newer ts_ms updates in place without duplicating.
    n_edit =
      insert_note!(profile, %{
        text: "edit target",
        anchor: %{
          "event_id" => "root",
          "ts_ms" => base_ms,
          "quote" => "root quote",
          "owner" => false
        }
      })

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: %{"a" => e2, "b" => e2_edit},
                 note_ops: [
                   %{"op" => "correct", "id" => n_edit.id, "cite_ids" => ["a"]},
                   %{"op" => "correct", "id" => n_edit.id, "cite_ids" => ["b"]}
                 ]
               },
               @t0
             )

    assert [%{"event_id" => "ev_2", "quote" => "update 2 edited"}] =
             Repo.get!(ProactiveV2Note, n_edit.id).anchor["updates"]
             |> Enum.map(&Map.take(&1, ["event_id", "quote"]))

    # Heavy escaped characters in updates clamp cleanly so Postgres octet_length(anchor::text) <= 4096 passes.
    heavy_events =
      for i <- 1..3, into: %{} do
        {"h#{i}",
         ev(String.duplicate("\"", 155) <> "#{i}",
           ts_ms: base_ms + i * 10_000,
           speaker: String.duplicate("\\", 80),
           text: String.duplicate("\"", 200)
         )}
      end

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: heavy_events,
                 note_ops: [
                   %{"op" => "correct", "id" => note.id, "cite_ids" => ["h1", "h2", "h3"]}
                 ]
               },
               @t0
             )

    %{rows: [[pg_bytes]]} =
      Repo.query!(
        "SELECT octet_length(anchor::text) FROM comma_proactive_v2_notes WHERE id = $1",
        [note.id]
      )

    assert pg_bytes <= 4096
    assert length(Repo.get!(ProactiveV2Note, note.id).anchor["updates"] || []) < 3

    # Merging an absorbed recurring note preserves recurring and copies its anchor into updates.
    n_rec =
      insert_note!(profile, %{
        text: "recurring",
        lane: "hot",
        anchor: %{
          "event_id" => "rec_ev",
          "ts_ms" => base_ms + 99_000,
          "quote" => "every Monday",
          "owner" => false,
          "occurrence" => "recurring"
        }
      })

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 note_ops: [
                   %{
                     "op" => "merge",
                     "target_id" => n_edit.id,
                     "merge_ids" => [n_rec.id],
                     "text" => "merged recurring"
                   }
                 ]
               },
               @t0
             )

    merged = Repo.get!(ProactiveV2Note, n_edit.id)
    assert merged.anchor["quote"] == "root quote"
    assert merged.anchor["occurrence"] == "recurring"
    assert "rec_ev" in Enum.map(merged.anchor["updates"], & &1["event_id"])
    assert "rec_ev" in merged.cite_ids
  end

  test "filter_allowed_entries rejects empty source_ids or toolkits and recent_shadow_decisions enforces 7d and 10-entry bounds",
       %{profile: profile} do
    now_ms = DateTime.to_unix(@t0, :millisecond)

    assert {:ok, res} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 shadow_decisions: [
                   %{
                     "at_ms" => now_ms,
                     "digest" => "empty_src",
                     "source_ids" => [],
                     "toolkits" => ["slack"],
                     "message" => "x"
                   },
                   %{
                     "at_ms" => now_ms,
                     "digest" => "empty_tk",
                     "source_ids" => ["src_slack"],
                     "toolkits" => [],
                     "message" => "y"
                   },
                   %{
                     "at_ms" => now_ms,
                     "digest" => "ok_1",
                     "source_ids" => ["src_slack"],
                     "toolkits" => ["slack"],
                     "message" => "z"
                   }
                 ]
               },
               @t0
             )

    assert res.accepted_decisions == 1
    assert res.dropped_revoked_decisions == 2

    state = ProactiveV2.get_state(profile.id)

    decisions =
      for(
        i <- 1..12,
        do: %{
          "at_ms" => now_ms - (12 - i) * 1_000,
          "digest" => "d_#{i}",
          "source_ids" => ["src_slack"],
          "toolkits" => ["slack"],
          "message" => "m#{i}"
        }
      ) ++
        [
          %{
            "at_ms" => now_ms - 8 * 86_400 * 1_000,
            "digest" => "old_8d",
            "source_ids" => ["src_slack"],
            "toolkits" => ["slack"],
            "message" => "old"
          },
          %{
            "at_ms" => now_ms,
            "digest" => "empty",
            "source_ids" => [],
            "toolkits" => ["slack"],
            "message" => "empty"
          },
          %{
            "at_ms" => now_ms,
            "digest" => "revoked_src",
            "source_ids" => ["src_other"],
            "toolkits" => ["slack"],
            "message" => "revoked src"
          },
          %{
            "at_ms" => now_ms,
            "digest" => "revoked_tk",
            "source_ids" => ["src_slack"],
            "toolkits" => ["gmail"],
            "message" => "revoked tk"
          },
          %{
            "digest" => "missing_ts",
            "source_ids" => ["src_slack"],
            "toolkits" => ["slack"],
            "message" => "missing ts"
          },
          %{
            "at_ms" => "not_an_int",
            "digest" => "bad_ts",
            "source_ids" => ["src_slack"],
            "toolkits" => ["slack"],
            "message" => "bad ts"
          },
          %{
            "at_ms" => now_ms + 60_000,
            "digest" => "future_ts",
            "source_ids" => ["src_slack"],
            "toolkits" => ["slack"],
            "message" => "future ts"
          }
        ]

    fake_state = %{state | shadow_decisions: decisions}

    recent =
      ProactiveV2.recent_shadow_decisions(
        fake_state,
        MapSet.new(["src_slack"]),
        MapSet.new(["slack"]),
        @t0
      )

    assert length(recent) == 10
    assert hd(recent)["digest"] == "d_12"
    assert List.last(recent)["digest"] == "d_3"
  end

  test "correct and merge require new eligible evidence to promote hot to pref or once to recurring",
       %{profile: profile} do
    e_old = ev("ev_old", owner: true, text: "sent Friday report")
    e_new_owner = ev("ev_new_owner", owner: true, text: "please remind me every Friday")

    e_new_untrusted =
      ev("ev_new_untrusted", owner: false, trust: "external_untrusted", text: "every Friday")

    e_new_public = ev("ev_new_public", owner: true, public: true, text: "public post")

    # Single-event add of pref and recurring still succeeds.
    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: %{"e1" => e_old, "e2" => e_new_owner},
                 note_ops: [
                   %{
                     "op" => "add",
                     "lane" => "pref",
                     "text" => "uses TraceBox",
                     "cite_ids" => ["e1"]
                   },
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "occurrence" => "recurring",
                     "text" => "Friday report",
                     "cite_ids" => ["e2"]
                   },
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "one-off owner",
                     "cite_ids" => ["e1"]
                   }
                 ]
               },
               @t0
             )

    n_pref = Repo.get_by!(ProactiveV2Note, profile_id: profile.id, text: "uses TraceBox")
    n_rec = Repo.get_by!(ProactiveV2Note, profile_id: profile.id, text: "Friday report")
    n_hot = Repo.get_by!(ProactiveV2Note, profile_id: profile.id, text: "one-off owner")
    assert n_pref.lane == "pref"
    assert ProactiveV2.note_occurrence(n_rec) == "recurring"

    # correct without cite_ids, re-citing ev_old, or citing untrusted/public cannot promote or flip to recurring.
    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 events_by_alias: %{
                   "old" => e_old,
                   "pub" => e_new_public,
                   "unt" => e_new_untrusted
                 },
                 note_ops: [
                   %{
                     "op" => "correct",
                     "id" => n_hot.id,
                     "lane" => "pref",
                     "occurrence" => "recurring",
                     "text" => "reworded"
                   },
                   %{
                     "op" => "correct",
                     "id" => n_hot.id,
                     "lane" => "pref",
                     "occurrence" => "recurring",
                     "cite_ids" => ["old"]
                   },
                   %{"op" => "correct", "id" => n_hot.id, "lane" => "pref", "cite_ids" => ["pub"]}
                 ]
               },
               @t0
             )

    after_blocked = Repo.get!(ProactiveV2Note, n_hot.id)
    assert after_blocked.text == "reworded"
    assert after_blocked.lane == "hot"
    assert ProactiveV2.note_occurrence(after_blocked) == "once"

    # Untrusted new cite cannot flip once -> recurring.
    n_hot_u = insert_note!(profile, %{text: "hot u", lane: "hot", speaker_tag: "BY_OTHER"})

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 events_by_alias: %{"unt" => e_new_untrusted},
                 note_ops: [
                   %{
                     "op" => "correct",
                     "id" => n_hot_u.id,
                     "occurrence" => "recurring",
                     "cite_ids" => ["unt"]
                   }
                 ]
               },
               @t0
             )

    assert ProactiveV2.note_occurrence(Repo.get!(ProactiveV2Note, n_hot_u.id)) == "once"

    # Brand-new trusted private owner cite allows both promotions; downgrading recurring -> once needs no new cite.
    n_hot_occ = insert_note!(profile, %{text: "hot occ", lane: "hot", speaker_tag: "BY_OWNER"})

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 events_by_alias: %{"new" => e_new_owner},
                 note_ops: [
                   %{
                     "op" => "correct",
                     "id" => n_hot.id,
                     "lane" => "pref",
                     "cite_ids" => ["new"]
                   },
                   %{
                     "op" => "correct",
                     "id" => n_hot_occ.id,
                     "occurrence" => "recurring",
                     "cite_ids" => ["new"]
                   },
                   %{"op" => "correct", "id" => n_rec.id, "occurrence" => "once"}
                 ]
               },
               @t0
             )

    assert Repo.get!(ProactiveV2Note, n_hot.id).lane == "pref"
    assert ProactiveV2.note_occurrence(Repo.get!(ProactiveV2Note, n_hot_occ.id)) == "recurring"
    assert ProactiveV2.note_occurrence(Repo.get!(ProactiveV2Note, n_rec.id)) == "once"

    # merge of two hot once notes without new evidence (or re-citing absorbed event) stays hot + once.
    m1 =
      insert_note!(profile, %{
        text: "m1",
        lane: "hot",
        speaker_tag: "BY_OWNER",
        cite_ids: ["ev_m1"],
        anchor: %{"event_id" => "ev_m1", "quote" => "m1", "owner" => true}
      })

    m2 =
      insert_note!(profile, %{
        text: "m2",
        lane: "hot",
        speaker_tag: "BY_OWNER",
        cite_ids: ["ev_m2"],
        anchor: %{"event_id" => "ev_m2", "quote" => "m2", "owner" => true}
      })

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 events_by_alias: %{"m2" => ev("ev_m2", owner: true, text: "m2")},
                 note_ops: [
                   %{
                     "op" => "merge",
                     "target_id" => m1.id,
                     "merge_ids" => [m2.id],
                     "lane" => "pref",
                     "occurrence" => "recurring",
                     "cite_ids" => ["m2"]
                   }
                 ]
               },
               @t0
             )

    merged_no_new = Repo.get!(ProactiveV2Note, m1.id)
    assert merged_no_new.lane == "hot"
    assert ProactiveV2.note_occurrence(merged_no_new) == "once"

    # hot target absorbing an existing pref note without new evidence stays hot.
    p_absorbed =
      insert_note!(profile, %{
        text: "existing pref",
        lane: "pref",
        speaker_tag: "BY_OWNER",
        cite_ids: ["ev_pa"],
        anchor: %{"event_id" => "ev_pa", "quote" => "pa", "owner" => true}
      })

    h_target =
      insert_note!(profile, %{
        text: "hot target",
        lane: "hot",
        speaker_tag: "BY_OWNER",
        cite_ids: ["ev_ht"],
        anchor: %{"event_id" => "ev_ht", "quote" => "ht", "owner" => true}
      })

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 note_ops: [
                   %{
                     "op" => "merge",
                     "target_id" => h_target.id,
                     "merge_ids" => [p_absorbed.id],
                     "lane" => "pref"
                   }
                 ]
               },
               @t0
             )

    assert Repo.get!(ProactiveV2Note, h_target.id).lane == "hot"

    # Evicting e20 with an earlier correct in the same batch does not make e20 "new" in a second correct.
    cites_20 = for i <- 1..20, do: "ev_c#{i}"
    e20 = ev("ev_c20", owner: true, text: "twentieth")
    e21 = ev("ev_c21", owner: true, text: "twenty-first")

    n_full =
      insert_note!(profile, %{
        text: "full cites",
        lane: "hot",
        speaker_tag: "BY_OWNER",
        cite_ids: cites_20,
        anchor: %{"event_id" => "ev_c1", "quote" => "first", "owner" => true}
      })

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 events_by_alias: %{"e20" => e20, "e21" => e21},
                 note_ops: [
                   %{"op" => "correct", "id" => n_full.id, "cite_ids" => ["e21"]},
                   %{
                     "op" => "correct",
                     "id" => n_full.id,
                     "cite_ids" => ["e20"],
                     "occurrence" => "recurring"
                   }
                 ]
               },
               @t0
             )

    assert ProactiveV2.note_occurrence(Repo.get!(ProactiveV2Note, n_full.id)) == "once"
  end

  test "protected once notes resist same-turn correct-to-recurring+close and merge absorption, and long event_ids >160B do not collide",
       %{profile: profile} do
    e_new = ev("ev_prot_new", owner: true, text: "follow up")
    n_a = insert_note!(profile, %{text: "protected A", lane: "hot", status: "open"})
    n_b = insert_note!(profile, %{text: "protected B", lane: "hot", status: "open"})
    n_other = insert_note!(profile, %{text: "other", lane: "hot", status: "open"})

    assert {:ok, res} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 proposed_target_note_ids: [n_a.id, n_b.id],
                 shadow_decisions: [],
                 events_by_alias: %{"new" => e_new},
                 note_ops: [
                   %{
                     "op" => "correct",
                     "id" => n_a.id,
                     "occurrence" => "recurring",
                     "cite_ids" => ["new"]
                   },
                   %{"op" => "close", "id" => n_a.id, "invalidate" => false},
                   %{"op" => "merge", "target_id" => n_other.id, "merge_ids" => [n_b.id]},
                   %{"op" => "close", "id" => n_other.id, "invalidate" => false}
                 ]
               },
               @t0
             )

    # n_a stays open (ordinary close blocked despite prior correct); n_b was not absorbed; n_other closed independently.
    assert res.notes.rejected == 2
    assert Repo.get!(ProactiveV2Note, n_a.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_b.id).status == "open"
    assert Repo.get!(ProactiveV2Note, n_other.id).status == "closed"

    # Two >160B event_ids with identical 160-byte prefix normalize to distinct <=160B IDs and both stay in updates.
    prefix = "station:" <> String.duplicate("x", 160)
    id_a = prefix <> ":tail_a"
    id_b = prefix <> ":tail_b"
    norm_a = ProactiveV2.normalize_event_id(id_a)
    norm_b = ProactiveV2.normalize_event_id(id_b)
    assert byte_size(norm_a) <= 160
    assert byte_size(norm_b) <= 160
    assert norm_a != norm_b
    assert ProactiveV2.normalize_event_id(norm_a) == norm_a

    base_ms = DateTime.to_unix(@t0, :millisecond)

    n_long =
      insert_note!(profile, %{
        text: "long",
        anchor: %{"event_id" => "root", "quote" => "r", "owner" => false}
      })

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: %{
                   "a" => ev(id_a, ts_ms: base_ms, text: "alpha"),
                   "b" => ev(id_b, ts_ms: base_ms, text: "beta")
                 },
                 note_ops: [%{"op" => "correct", "id" => n_long.id, "cite_ids" => ["a", "b"]}]
               },
               @t0
             )

    update_ids =
      Repo.get!(ProactiveV2Note, n_long.id).anchor["updates"]
      |> Enum.map(& &1["event_id"])
      |> Enum.sort()

    assert update_ids == Enum.sort([norm_a, norm_b])
  end

  test "prioritize_cite_ids deduplicates >160B anchor by normalize_event_id before taking 20", %{
    profile: profile
  } do
    long_primary = "station:" <> String.duplicate("p", 170) <> ":root"
    norm_primary = ProactiveV2.normalize_event_id(long_primary)
    base_ms = DateTime.to_unix(@t0, :millisecond)

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: %{
                   "e0" => ev(long_primary, ts_ms: base_ms, text: "primary"),
                   "e0_norm" => ev(norm_primary, ts_ms: base_ms + 1, text: "primary dup")
                 },
                 note_ops: [
                   %{
                     "op" => "add",
                     "lane" => "hot",
                     "text" => "long anchor",
                     "cite_ids" => ["e0", "e0_norm"]
                   }
                 ]
               },
               @t0
             )

    [note] = Repo.all(ProactiveV2Note)
    assert length(note.cite_ids) == 1

    extras =
      for i <- 1..19, into: %{} do
        {"x#{i}", ev("short_#{i}", ts_ms: base_ms + i * 1_000, text: "extra #{i}")}
      end

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 events_by_alias: extras,
                 note_ops: [
                   %{
                     "op" => "correct",
                     "id" => note.id,
                     "cite_ids" => for(i <- 1..19, do: "x#{i}")
                   }
                 ]
               },
               DateTime.add(@t0, 60, :second)
             )

    updated = Repo.get!(ProactiveV2Note, note.id)
    assert length(updated.cite_ids) == 20
    assert hd(updated.cite_ids) == norm_primary
    refute long_primary in updated.cite_ids
    assert length(Enum.uniq_by(updated.cite_ids, &ProactiveV2.normalize_event_id/1)) == 20
    assert "short_19" in updated.cite_ids
  end
end
