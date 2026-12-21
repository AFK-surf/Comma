defmodule SalixStore.StatementListTest do
  use SystemsClock.Case, async: true

  alias SalixStore.StatementList

  test "redact/1 scrubs credential patterns while preserving hashes, UUIDs, paths, and env refs" do
    blob_hex = "0123456789abcdef0123456789abcdef"
    git_sha = "27918d3ac82283382ffbad99adee173171a81937"
    dashed_uuid = "550e8400-e29b-41d4-a716-446655440000"
    jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.abcdefghijklmno"

    safe =
      "blob=#{blob_hex} commit=#{git_sha} uuid=#{dashed_uuid} secret: $OPENAI_PROD api_key: ${STRIPE_KEY} private_key: \"~/.ssh/id_ed25519\" token: \"/etc/secrets/token\" my_nonsecret=value12345 token_count: 1234567890 db_password=${DB_PASSWORD} slack_token: \"/etc/secrets/slack\""

    assert StatementList.redact(safe) == safe

    sensitive =
      ~s(token ghp_abcdefghijklmnopqrstuvwx AKIAIOSFODNN7EXAMPLE Bearer abcdefghijklmnopqrstuv #{jwt} {"password": "hunter2pass"} {"password": "it's_a_secret", "blob_id": "#{blob_hex}"} "client_secret":"abc123def456" 'api_key': 'p@ss\\"word#123' 'token': 'say "hi" secret' password: HUNTER2PASSWORD db_password=hunter2pass slack_token=x12345678 api_token=abcdefgh1234 id_token=fixture_tok_1234 PROD_API_KEY="supersecret1" GITHUB_ACCESS_TOKEN=fixture_tok_1234)

    scrubbed = StatementList.redact(sensitive)

    refute scrubbed =~ "ghp_abcdefghijklmnopqrstuvwx"
    refute scrubbed =~ "AKIAIOSFODNN7EXAMPLE"
    refute scrubbed =~ "abcdefghijklmnopqrstuv"
    refute scrubbed =~ "eyJhbGciOiJIUzI1NiJ9"
    refute scrubbed =~ "hunter2pass"
    refute scrubbed =~ "it's_a_secret"
    refute scrubbed =~ "abc123def456"
    refute scrubbed =~ "p@ss"
    refute scrubbed =~ "word#123"
    refute scrubbed =~ ~s(say "hi" secret)
    refute scrubbed =~ "HUNTER2PASSWORD"
    refute scrubbed =~ "x12345678"
    refute scrubbed =~ "abcdefgh1234"
    refute scrubbed =~ "fixture_tok_1234"
    refute scrubbed =~ "supersecret1"
    assert scrubbed =~ "db_password=[redacted]"
    assert scrubbed =~ "slack_token=[redacted]"
    assert scrubbed =~ "api_token=[redacted]"
    assert scrubbed =~ "id_token=[redacted]"
    assert scrubbed =~ ~s(PROD_API_KEY="[redacted]")
    assert scrubbed =~ "GITHUB_ACCESS_TOKEN=[redacted]"
    assert scrubbed =~ blob_hex
    assert scrubbed =~ "[redacted]"
  end

  test "normalize_operations/2 applies transform_text with redact/1" do
    assert {:ok, [%{"op" => "add", "text" => text}]} =
             StatementList.normalize_operations(
               [%{"op" => "add", "text" => "key: sk-1234567890abcdefghij"}],
               transform_text: &StatementList.redact/1
             )

    refute text =~ "sk-1234567890abcdefghij"
    assert text =~ "[redacted]"
  end

  test "contains_credential?/1 detects JSON passwords, JWTs, AWS AKIA, and GitLab tokens while allowing safe refs" do
    assert StatementList.contains_credential?(~s({"password": "hunter2pass"}))

    assert StatementList.contains_credential?(
             "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.abcdefghijklmno"
           )

    assert StatementList.contains_credential?("key AKIAIOSFODNN7EXAMPLE")
    assert StatementList.contains_credential?("glpat-1234567890abcdef")
    assert StatementList.contains_credential?("access_token=abcd1234efgh5678")
    assert StatementList.contains_credential?("auth_token: zzzz9999yyyy")
    assert StatementList.contains_credential?("refresh_token=rrrr8888ssss")
    assert StatementList.contains_credential?("bot_token=bbbb7777cccc")
    assert StatementList.contains_credential?("db_password=hunter2pass")
    assert StatementList.contains_credential?("slack_token=x12345678")
    assert StatementList.contains_credential?("api_token=abcdefgh1234")
    assert StatementList.contains_credential?("id_token=fixture_tok_1234")
    assert StatementList.contains_credential?(~s(PROD_API_KEY="supersecret1"))
    assert StatementList.contains_credential?("GITHUB_ACCESS_TOKEN=fixture_tok_1234")
    assert StatementList.contains_credential?("sk-abc123456789")

    refute StatementList.contains_credential?(
             "blob=0123456789abcdef0123456789abcdef uuid=550e8400-e29b-41d4-a716-446655440000"
           )

    refute StatementList.contains_credential?(~s(private_key: "~/.ssh/id_ed25519"))
    refute StatementList.contains_credential?("api_key: ${STRIPE_KEY}")
    refute StatementList.contains_credential?("db_password=${DB_PASSWORD}")
    refute StatementList.contains_credential?(~s(slack_token: "/etc/secrets/slack"))
    refute StatementList.contains_credential?("my_nonsecret=value12345")
    refute StatementList.contains_credential?("token_count: 1234567890")
    refute StatementList.contains_credential?("Prefer Bearer authentication")
    refute StatementList.contains_credential?("Use token: false for local dev")
  end
end
