defmodule SalixAgent.Loops.WebhookCompactorTest do
  use ExUnit.Case, async: true

  alias SalixAgent.Loops.WebhookCompactor

  defp github_pr_payload(target_bytes) do
    noise_urls =
      for i <- 1..45, into: %{} do
        {"extra_#{i}_url", "https://api.github.com/repos/AFK-surf/Cue/resource/#{i}"}
      end

    repo =
      Map.merge(
        %{
          "id" => 123_456,
          "node_id" => "R_kgDOExample",
          "name" => "Cue",
          "full_name" => "AFK-surf/Cue",
          "private" => true,
          "html_url" => "https://github.com/AFK-surf/Cue",
          "url" => "https://api.github.com/repos/AFK-surf/Cue",
          "permissions" => %{"admin" => true, "push" => true, "pull" => true},
          "topics" => ["elixir", "salix", "comma", "agents"],
          "owner" => %{
            "login" => "AFK-surf",
            "id" => 99,
            "node_id" => "O_kgDOExample",
            "avatar_url" => "https://avatars.githubusercontent.com/u/99",
            "gravatar_id" => ""
          }
        },
        noise_urls
      )

    base_payload = %{
      "action" => "opened",
      "number" => 5432,
      "pull_request" => %{
        "id" => 998_877,
        "node_id" => "PR_kwDOExample",
        "number" => 5432,
        "state" => "open",
        "title" => "feat(loops): compact large webhook payloads",
        "body" => String.duplicate("详情说明abc", 300),
        "draft" => false,
        "merged" => false,
        "mergeable" => true,
        "html_url" => "https://github.com/AFK-surf/Cue/pull/5432",
        "url" => "https://api.github.com/repos/AFK-surf/Cue/pulls/5432",
        "diff_url" => "https://github.com/AFK-surf/Cue/pull/5432.diff",
        "patch_url" => "https://github.com/AFK-surf/Cue/pull/5432.patch",
        "commits_url" => "https://api.github.com/repos/AFK-surf/Cue/pulls/5432/commits",
        "review_comments_url" => "https://api.github.com/repos/AFK-surf/Cue/pulls/5432/comments",
        "created_at" => "2026-11-30T10:00:00Z",
        "updated_at" => "2026-11-30T10:05:00Z",
        "user" => %{
          "login" => "lin",
          "id" => 42,
          "node_id" => "MDQ6VXNlcjQy",
          "avatar_url" => "https://avatars.githubusercontent.com/u/42",
          "gravatar_id" => "",
          "followers_url" => "https://api.github.com/users/lin/followers"
        },
        "head" => %{
          "label" => "AFK-surf:feat/loops",
          "ref" => "feat/loops",
          "sha" => "0123456789abcdef0123456789abcdef01234567",
          "repo" => repo
        },
        "base" => %{
          "label" => "AFK-surf:main",
          "ref" => "main",
          "sha" => "fedcba9876543210fedcba9876543210fedcba98",
          "repo" => repo
        }
      },
      "repository" => repo,
      "sender" => %{
        "login" => "lin",
        "id" => 42,
        "node_id" => "MDQ6VXNlcjQy",
        "avatar_url" => "https://avatars.githubusercontent.com/u/42",
        "gravatar_id" => ""
      }
    }

    current = byte_size(Jason.encode!(base_payload))
    pad = max(target_bytes - current, 0)

    if pad > 0 do
      put_in(
        base_payload,
        ["pull_request", "body"],
        base_payload["pull_request"]["body"] <> String.duplicate("x", pad)
      )
    else
      base_payload
    end
  end

  test "small payloads without routing headers pass through unchanged" do
    payload = %{"action" => "done", "nested" => %{"count" => 3}}

    assert WebhookCompactor.compact(payload, %{}) == payload

    assert WebhookCompactor.compact(payload, %{
             "user-agent" => "curl/8.0",
             "x-github-delivery" => "deliv-1"
           }) == payload
  end

  test "small payloads with routing headers attach _webhook.headers when fitting in 16 KiB" do
    payload = %{"action" => "opened", "number" => 7}

    headers = [
      {"X-GitHub-Event", "  pull_request  "},
      {"X-GitHub-Delivery", "deliv-7"},
      {"Authorization", "Bearer secret"},
      {"X-Custom", "ignored"}
    ]

    result = WebhookCompactor.compact(payload, headers, event_id: "deliv-7", topic: "webhook")

    assert result["action"] == "opened"
    assert result["number"] == 7

    assert result["_webhook"] == %{
             "headers" => %{
               "x-github-event" => "pull_request",
               "x-github-delivery" => "deliv-7"
             }
           }

    # Top-level _webhook is server-reserved: stripped without routing headers and
    # replaced with server metadata when routing headers are present.
    spoofed = Map.put(payload, "_webhook", %{"spoofed" => true, "truncated" => false})
    assert WebhookCompactor.compact(spoofed, %{}) == payload

    replaced = WebhookCompactor.compact(spoofed, headers, event_id: "deliv-7", topic: "webhook")

    assert replaced["_webhook"] == %{
             "headers" => %{"x-github-event" => "pull_request", "x-github-delivery" => "deliv-7"}
           }

    # Small payload whose full envelope crosses 16 KiB falls back to compaction.
    long_id = String.duplicate("e", 120)
    near_cap = %{"action" => "opened", "blob" => String.duplicate("a", 16_250)}
    assert byte_size(Jason.encode!(near_cap)) < 16 * 1024
    {:ok, env_bytes} = WebhookCompactor.envelope_encoded_bytes(long_id, "webhook", near_cap)
    assert env_bytes > 16 * 1024

    compacted = WebhookCompactor.compact(near_cap, headers, event_id: long_id, topic: "webhook")
    assert byte_size(Jason.encode!(compacted)) <= 12 * 1024

    {:ok, compacted_env_bytes} =
      WebhookCompactor.envelope_encoded_bytes(long_id, "webhook", compacted)

    assert compacted_env_bytes <= 16 * 1024
    assert compacted["_webhook"]["truncated"] == true
    assert compacted["_webhook"]["headers"]["x-github-event"] == "pull_request"
  end

  test "truncate_utf8 and header sanitization preserve valid UTF-8 and drop invalid Latin-1 bytes" do
    # Each Chinese character is 3 bytes.
    zh = String.duplicate("中", 60)
    truncated = WebhookCompactor.truncate_utf8(zh, 128)
    assert String.valid?(truncated)
    assert byte_size(truncated) == 126

    # Invalid UTF-8 shorter than max_bytes still yields valid UTF-8.
    bad = <<"Caf", 0xE9>>
    assert WebhookCompactor.truncate_utf8(bad, 128) == "Caf"

    headers =
      WebhookCompactor.sanitize_headers([
        {"User-Agent", bad},
        {"X-GitHub-Event", "push"}
      ])

    refute Map.has_key?(headers, "user-agent")
    assert headers == %{"x-github-event" => "push"}

    # Invalid header never breaks encoding or wipes the payload.
    result =
      WebhookCompactor.compact(
        %{"action" => "pushed", "ref" => "refs/heads/main"},
        [{"User-Agent", bad}, {"X-GitHub-Event", "push"}],
        event_id: "e1",
        topic: "webhook"
      )

    assert {:ok, _} = Jason.encode(result)
    assert result["action"] == "pushed"
    assert result["ref"] == "refs/heads/main"
    assert result["_webhook"] == %{"headers" => %{"x-github-event" => "push"}}
  end

  test "80+ KiB GitHub pull_request payload compacts deterministically under 12 KiB and 1024 nodes" do
    payload = github_pr_payload(85_000)
    raw_bytes = byte_size(Jason.encode!(payload))
    assert raw_bytes >= 80_000

    headers = %{
      "x-github-event" => "pull_request",
      "x-github-delivery" => "gh-deliv-1"
    }

    compacted = WebhookCompactor.compact(payload, headers)
    assert compacted == WebhookCompactor.compact(payload, headers)

    encoded = Jason.encode!(compacted)
    assert byte_size(encoded) <= 12 * 1024
    assert WebhookCompactor.node_count(compacted) <= 1_024

    assert compacted["action"] == "opened"
    assert compacted["number"] == 5432
    assert get_in(compacted, ["repository", "full_name"]) == "AFK-surf/Cue"

    assert get_in(compacted, ["pull_request", "head", "sha"]) ==
             "0123456789abcdef0123456789abcdef01234567"

    assert get_in(compacted, ["pull_request", "draft"]) == false

    assert get_in(compacted, ["pull_request", "html_url"]) ==
             "https://github.com/AFK-surf/Cue/pull/5432"

    assert get_in(compacted, ["pull_request", "diff_url"]) ==
             "https://github.com/AFK-surf/Cue/pull/5432.diff"

    assert get_in(compacted, ["pull_request", "patch_url"]) ==
             "https://github.com/AFK-surf/Cue/pull/5432.patch"

    assert byte_size(get_in(compacted, ["pull_request", "body"])) <= 512
    assert String.valid?(get_in(compacted, ["pull_request", "body"]))

    # Noise keys dropped.
    refute Map.has_key?(compacted["repository"], "node_id")
    refute Map.has_key?(compacted["repository"], "permissions")
    refute Map.has_key?(compacted["repository"], "topics")
    refute Map.has_key?(compacted["repository"], "extra_1_url")
    refute Map.has_key?(compacted["sender"], "avatar_url")
    refute Map.has_key?(compacted["sender"], "gravatar_id")

    assert compacted["_webhook"] == %{
             "truncated" => true,
             "original_bytes" => raw_bytes,
             "headers" => headers
           }
  end

  test "extreme inputs converge safely under 12 KiB and 1024 nodes without raising" do
    # 1. 2 MiB single string field
    two_mib = %{"action" => "opened", "body" => String.duplicate("中", 700_000)}
    c1 = WebhookCompactor.compact(two_mib, %{"x-github-event" => "issues"})
    assert byte_size(Jason.encode!(c1)) <= 12 * 1024
    assert WebhookCompactor.node_count(c1) <= 1_024
    assert c1["action"] == "opened"
    assert String.valid?(c1["body"])
    assert c1["_webhook"]["truncated"] == true
    assert c1["_webhook"]["original_bytes"] > 2_000_000

    # 2. 200-level deep nesting
    deep =
      Enum.reduce(1..200, %{"sha" => "deadbeef"}, fn _, acc ->
        %{"data" => acc}
      end)

    c2 = WebhookCompactor.compact(deep, %{})
    assert byte_size(Jason.encode!(c2)) <= 12 * 1024
    assert WebhookCompactor.node_count(c2) <= 1_024
    assert c2["_webhook"]["truncated"] == true

    # 3. Huge array (5000 items)
    huge_array = %{
      "action" => "synchronize",
      "items" => Enum.map(1..5_000, &%{"id" => &1, "title" => "item-#{&1}"})
    }

    c3 = WebhookCompactor.compact(huge_array, %{})
    assert byte_size(Jason.encode!(c3)) <= 12 * 1024
    assert WebhookCompactor.node_count(c3) <= 1_024
    assert c3["action"] == "synchronize"
    assert length(c3["items"]) <= 5
    assert c3["_webhook"]["truncated"] == true

    # 4. Huge flat map (5000 keys) — deterministic extra key selection & >128B key dropped
    long_key = String.duplicate("k", 129)

    huge_map =
      Enum.reduce(
        1..5_000,
        %{
          "action" => "closed",
          "number" => 99,
          "download_url" => "https://files.example.com/report.pdf",
          long_key => "too-long-key"
        },
        fn i, acc ->
          Map.put(acc, "field_#{i}", String.duplicate("v", 40))
        end
      )

    c4 = WebhookCompactor.compact(huge_map, %{})
    assert c4 == WebhookCompactor.compact(huge_map, %{})
    assert byte_size(Jason.encode!(c4)) <= 12 * 1024
    assert WebhookCompactor.node_count(c4) <= 1_024
    assert c4["action"] == "closed"
    assert c4["number"] == 99
    assert c4["download_url"] == "https://files.example.com/report.pdf"
    refute Map.has_key?(c4, long_key)
    assert c4["_webhook"]["truncated"] == true

    # 5. Non-encodable input never raises
    c5 = WebhookCompactor.compact({:not, :json}, %{})
    assert c5["_webhook"]["truncated"] == true
  end

  test "numeric_expansion_bytes is 0 for ordinary floats/ints and exact for scientific floats and >64-bit ints" do
    # Ordinary floats and i64/u64 ints have zero expansion margin.
    ordinary = %{"vals" => List.duplicate(0.5, 1_000), "n" => 18_446_744_073_709_551_615}
    assert WebhookCompactor.numeric_expansion_bytes(ordinary) == 0

    assert WebhookCompactor.compact(ordinary, %{}, event_id: "ord-1", topic: "webhook") ==
             ordinary

    # Scientific-notation floats expand up to the 24-byte IEEE-754 f64 hard ceiling
    # in serde_json 1.0.151 (e.g. 1.2e-5 -> 6B + 18B = 24B; 1.5e-24 -> 7B + 17B = 24B,
    # covering 1-ULP re-encoding to "1.4999999999999998e-24" = 22B).
    assert WebhookCompactor.numeric_expansion_bytes(1.2e-5) == 18
    assert WebhookCompactor.numeric_expansion_bytes(1.5e-24) == 17

    # Out-of-u64 integer 18_446_744_073_709_551_616 (20B) expands up to 24B f64 (+4B).
    assert WebhookCompactor.numeric_expansion_bytes(18_446_744_073_709_551_616) == 4
    assert WebhookCompactor.numeric_expansion_bytes(-9_223_372_036_854_775_809) == 4
  end
end
