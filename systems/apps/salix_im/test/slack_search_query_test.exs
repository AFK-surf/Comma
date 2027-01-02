defmodule SalixIM.Provider.Slack.SearchQueryTest do
  use SystemsClock.Case, async: true

  alias SalixIM.Provider.Slack.SearchQuery

  test "parses keywords, phrases, from, in, dates, and has:file" do
    assert {:ok, parsed} =
             SearchQuery.parse(
               ~s(from:<@U12345678> in:C12345678 after:2026-01-01 before:2026-02-01 has:file "api gateway" deploy)
             )

    assert parsed.actor_id == "U12345678"
    assert parsed.channel_id == "C12345678"
    assert parsed.after_date == ~D[2026-01-01]
    assert parsed.before_date == ~D[2026-02-01]
    assert parsed.has_file
    assert parsed.clauses == [["api gateway", "deploy"]]
    assert parsed.exclude_terms == []
  end

  test "rejects unquoted colon tokens with actionable quote guidance and accepts quoted literals" do
    assert {:error, err} = SearchQuery.parse("backlog: 32")
    assert err =~ ~s(unsupported modifier "backlog:")
    assert err =~ "double quotes"

    assert {:error, url_err} = SearchQuery.parse("https://example.com")
    assert url_err =~ ~s(unsupported modifier "https://example.com")
    assert url_err =~ "double quotes"

    assert {:error, on_err} = SearchQuery.parse("on:2026-01-01 deploy")
    assert on_err =~ ~s(unsupported modifier "on:2026-01-01")
    assert on_err =~ "after:YYYY-MM-DD"

    assert {:error, has_err} = SearchQuery.parse("has:link deploy")
    assert has_err =~ ~s(unsupported modifier "has:link")
    assert has_err =~ "has:file"

    assert {:error, neg_err} = SearchQuery.parse("-from:U12345678 deploy")
    assert neg_err =~ ~s(unsupported modifier "-from:U12345678")
    assert neg_err =~ "double quotes"

    assert {:ok, quoted} = SearchQuery.parse(~s("backlog: 32" "https://example.com"))
    assert quoted.clauses == [["backlog: 32", "https://example.com"]]
  end

  test "rejects more than 8 search terms with an explicit error" do
    assert {:error, "too many search terms (max 8)"} =
             SearchQuery.parse("t1 t2 t3 t4 t5 t6 t7 t8 t9")
  end

  test "unwraps Slack channel mentions with pipe labels" do
    assert {:ok, parsed} = SearchQuery.parse("in:<#C12345678|ops> deploy")
    assert parsed.channel_id == "C12345678"
    assert parsed.clauses == [["deploy"]]

    assert {:ok, trimmed} = SearchQuery.parse("in:<#c12345678|ops-alerts>")
    assert trimmed.channel_id == "C12345678"

    assert {:ok, bare} = SearchQuery.parse("in:<#C12345678>")
    assert bare.channel_id == "C12345678"
  end
end
