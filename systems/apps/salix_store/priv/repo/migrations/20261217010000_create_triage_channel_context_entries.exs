defmodule SalixStore.Repo.Migrations.CreateTriageChannelContextEntries do
  use Ecto.Migration

  @t "triage_channel_context_entries"

  @expected_columns [
    ["entry_id", "text", true, "", ""],
    ["tenant_id", "text", true, "", ""],
    ["project_id", "text", true, "", ""],
    ["agent_id", "text", true, "", ""],
    ["provider", "text", true, "", ""],
    ["lark_provider", "text", false, "", ""],
    ["slack_provider", "text", false, "", ""],
    ["connect_id", "text", true, "", ""],
    ["chat_id", "text", true, "", ""],
    ["authority_generation", "bigint", true, "", ""],
    ["kind", "text", true, "", ""],
    ["subject_key", "text", true, "", ""],
    ["value_key", "text", true, "", ""],
    ["evidence_key", "text", true, "", ""],
    ["state", "text", true, "", ""],
    ["payload", "jsonb", true, "", ""],
    ["resolved_at", "timestamp with time zone", false, "", ""],
    ["superseded_by", "text", false, "", ""],
    [
      "search_terms",
      "text[]",
      false,
      "s",
      "triage_context_search_terms(((COALESCE((payload ->> 'subject'::text), ''::text) || ' '::text) || COALESCE((payload ->> 'value'::text), ''::text)))"
    ],
    ["inserted_at", "timestamp with time zone", true, "", "now()"],
    ["updated_at", "timestamp with time zone", true, "", "now()"]
  ]

  @expected_shape_def "CHECK ((((btrim(entry_id) <> ''::text) AND (btrim(tenant_id) <> ''::text) AND (btrim(project_id) <> ''::text) AND (btrim(agent_id) <> ''::text) AND (btrim(connect_id) <> ''::text) AND (btrim(chat_id) <> ''::text) AND (authority_generation > 0) AND (kind = ANY (ARRAY['project_fact'::text, 'decision'::text])) AND (subject_key ~ '^[0-9a-f]{64}$'::text) AND (value_key ~ '^[0-9a-f]{64}$'::text) AND (evidence_key ~ '^[0-9a-f]{64}$'::text) AND (state = ANY (ARRAY['active'::text, 'proposed'::text, 'resolved'::text, 'superseded'::text])) AND (jsonb_typeof(payload) = 'object'::text) AND (jsonb_typeof((payload -> 'knowledge_scope'::text)) = 'string'::text) AND ((payload ->> 'knowledge_scope'::text) = 'channel'::text) AND (jsonb_typeof((payload -> 'channel_key'::text)) = 'string'::text) AND ((payload ->> 'channel_key'::text) = ((provider || ':'::text) || chat_id)) AND (jsonb_typeof((payload -> 'connect_id'::text)) = 'string'::text) AND ((payload ->> 'connect_id'::text) = connect_id) AND (jsonb_typeof((payload -> 'authority_generation'::text)) = 'number'::text) AND ((payload ->> 'authority_generation'::text) = (authority_generation)::text) AND (((provider = ANY (ARRAY['feishu'::text, 'lark'::text, 'telegram'::text])) AND (lark_provider IS NOT NULL) AND (lark_provider = provider) AND (slack_provider IS NULL)) OR ((provider = 'slack'::text) AND (slack_provider IS NOT NULL) AND (slack_provider = 'slack'::text) AND (lark_provider IS NULL))) AND (((state = 'resolved'::text) AND (resolved_at IS NOT NULL)) OR ((state <> 'resolved'::text) AND (resolved_at IS NULL))) AND (((state = 'superseded'::text) AND (superseded_by IS NOT NULL)) OR ((state <> 'superseded'::text) AND (superseded_by IS NULL)))) IS TRUE))"

  def up do
    sql!("""
    CREATE TABLE IF NOT EXISTS #{@t} (
      entry_id text COLLATE "C" PRIMARY KEY, tenant_id text COLLATE "C" NOT NULL,
      project_id text COLLATE "C" NOT NULL, agent_id text COLLATE "C" NOT NULL,
      provider text COLLATE "C" NOT NULL, lark_provider text COLLATE "C", slack_provider text COLLATE "C",
      connect_id text COLLATE "C" NOT NULL, chat_id text COLLATE "C" NOT NULL,
      authority_generation bigint NOT NULL, kind text COLLATE "C" NOT NULL,
      subject_key text COLLATE "C" NOT NULL, value_key text COLLATE "C" NOT NULL,
      evidence_key text COLLATE "C" NOT NULL, state text COLLATE "C" NOT NULL,
      payload jsonb NOT NULL, resolved_at timestamptz, superseded_by text COLLATE "C",
      search_terms text[] GENERATED ALWAYS AS (
        triage_context_search_terms(coalesce(payload->>'subject', '') || ' ' || coalesce(payload->>'value', ''))
      ) STORED,
      inserted_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT triage_channel_context_entries_exact_uniq UNIQUE (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key),
      CONSTRAINT triage_channel_context_entries_gen_entry_uniq UNIQUE (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, entry_id),
      CONSTRAINT triage_channel_context_entries_superseded_fkey FOREIGN KEY (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, superseded_by) REFERENCES #{@t} (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, entry_id) ON DELETE NO ACTION,
      CONSTRAINT triage_channel_context_entries_lark_chat_fkey FOREIGN KEY (tenant_id, lark_provider, connect_id, chat_id) REFERENCES lark_suite_triage_chats (tenant_id, provider, connect_id, chat_id) ON DELETE CASCADE,
      CONSTRAINT triage_channel_context_entries_slack_chat_fkey FOREIGN KEY (tenant_id, slack_provider, connect_id, chat_id) REFERENCES slack_group_triage_chats (tenant_id, provider, connect_id, chat_id) ON DELETE CASCADE,
      CONSTRAINT triage_channel_context_entries_shape CHECK ((
        btrim(entry_id) <> '' AND btrim(tenant_id) <> '' AND btrim(project_id) <> '' AND
        btrim(agent_id) <> '' AND btrim(connect_id) <> '' AND btrim(chat_id) <> '' AND
        authority_generation > 0 AND kind IN ('project_fact', 'decision') AND
        subject_key ~ '^[0-9a-f]{64}$' AND value_key ~ '^[0-9a-f]{64}$' AND evidence_key ~ '^[0-9a-f]{64}$' AND
        state IN ('active', 'proposed', 'resolved', 'superseded') AND jsonb_typeof(payload) = 'object' AND
        jsonb_typeof(payload->'knowledge_scope') = 'string' AND payload->>'knowledge_scope' = 'channel' AND
        jsonb_typeof(payload->'channel_key') = 'string' AND payload->>'channel_key' = (provider || ':' || chat_id) AND
        jsonb_typeof(payload->'connect_id') = 'string' AND payload->>'connect_id' = connect_id AND
        jsonb_typeof(payload->'authority_generation') = 'number' AND
        payload->>'authority_generation' = authority_generation::text AND
        ((provider IN ('feishu', 'lark', 'telegram') AND lark_provider IS NOT NULL AND lark_provider = provider AND slack_provider IS NULL)
         OR (provider = 'slack' AND slack_provider IS NOT NULL AND slack_provider = 'slack' AND lark_provider IS NULL)) AND
        ((state = 'resolved' AND resolved_at IS NOT NULL) OR (state <> 'resolved' AND resolved_at IS NULL)) AND
        ((state = 'superseded' AND superseded_by IS NOT NULL) OR (state <> 'superseded' AND superseded_by IS NULL))
      ) IS TRUE)
    )
    """)

    for s <- [
          "CREATE UNIQUE INDEX IF NOT EXISTS #{@t}_active_subject_idx ON #{@t} (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key) WHERE state = 'active'",
          "CREATE INDEX IF NOT EXISTS #{@t}_lark_fk_idx ON #{@t} (tenant_id, lark_provider, connect_id, chat_id) WHERE lark_provider IS NOT NULL",
          "CREATE INDEX IF NOT EXISTS #{@t}_slack_fk_idx ON #{@t} (tenant_id, slack_provider, connect_id, chat_id) WHERE slack_provider IS NOT NULL",
          "CREATE INDEX IF NOT EXISTS #{@t}_revocation_idx ON #{@t} (tenant_id, provider, connect_id, chat_id) WHERE state = 'active'",
          "CREATE INDEX IF NOT EXISTS #{@t}_shadow_idx ON #{@t} (tenant_id, provider, connect_id, chat_id, authority_generation, project_id, kind, lower(btrim(COALESCE(payload->>'subject', '')))) WHERE state = 'active'",
          "CREATE INDEX IF NOT EXISTS #{@t}_recent_idx ON #{@t} (tenant_id, provider, connect_id, chat_id, authority_generation, project_id, updated_at DESC, entry_id DESC) WHERE state = 'active'",
          "CREATE INDEX IF NOT EXISTS #{@t}_search_idx ON #{@t} USING gin (search_terms) WITH (fastupdate = off) WHERE state = 'active'"
        ],
        do: sql!(s)

    verify_catalog!()
  end

  def down, do: sql!("DROP TABLE IF EXISTS #{@t}")
  defp sql!(stmt), do: repo().query!(stmt, [])
  defp norm(s), do: s |> String.replace(~r/\s+/, " ") |> String.trim()

  defp verify_catalog! do
    cols =
      repo().query!(
        "SELECT a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull, a.attgenerated::text, COALESCE(pg_get_expr(d.adbin, d.adrelid), '') FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum WHERE a.attrelid = '#{@t}'::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum",
        []
      ).rows
      |> Enum.map(fn [n, t, nn, g, expr] -> [n, t, nn, g, norm(expr)] end)

    unless cols == @expected_columns, do: raise("#{@t} columns mismatch: #{inspect(cols)}")

    case repo().query!(
           "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = '#{@t}'::regclass AND contype = 'p'",
           []
         ).rows do
      [[pk]] ->
        unless norm(pk) == "PRIMARY KEY (entry_id)", do: raise("#{@t} pkey mismatch: #{pk}")

      other ->
        raise "#{@t} pkey missing: #{inspect(other)}"
    end

    expected_constraints = [
      {"exact_uniq", "u", " ",
       "UNIQUE (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key)"},
      {"gen_entry_uniq", "u", " ",
       "UNIQUE (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, entry_id)"},
      {"superseded_fkey", "f", "a",
       "FOREIGN KEY (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, superseded_by) REFERENCES #{@t}(tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, entry_id)"},
      {"lark_chat_fkey", "f", "c",
       "FOREIGN KEY (tenant_id, lark_provider, connect_id, chat_id) REFERENCES lark_suite_triage_chats(tenant_id, provider, connect_id, chat_id) ON DELETE CASCADE"},
      {"slack_chat_fkey", "f", "c",
       "FOREIGN KEY (tenant_id, slack_provider, connect_id, chat_id) REFERENCES slack_group_triage_chats(tenant_id, provider, connect_id, chat_id) ON DELETE CASCADE"},
      {"shape", "c", " ", @expected_shape_def}
    ]

    for {suffix, typ, del, expected_def} <- expected_constraints, name = "#{@t}_#{suffix}" do
      case repo().query!(
             "SELECT convalidated, contype::text, confdeltype::text, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = '#{@t}'::regclass AND conname = $1",
             [name]
           ).rows do
        [[true, ^typ, ^del, defn]] ->
          unless norm(defn) == expected_def, do: raise("#{name} incompatible: #{defn}")

        other ->
          raise "#{name} invalid: #{inspect(other)}"
      end
    end

    [[schema]] = repo().query!("SELECT current_schema()", []).rows
    rel = "#{schema}.#{@t}"

    expected_indexes = [
      {"active_subject_idx",
       "CREATE UNIQUE INDEX #{@t}_active_subject_idx ON #{rel} USING btree (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key) WHERE (state = 'active'::text)"},
      {"lark_fk_idx",
       "CREATE INDEX #{@t}_lark_fk_idx ON #{rel} USING btree (tenant_id, lark_provider, connect_id, chat_id) WHERE (lark_provider IS NOT NULL)"},
      {"slack_fk_idx",
       "CREATE INDEX #{@t}_slack_fk_idx ON #{rel} USING btree (tenant_id, slack_provider, connect_id, chat_id) WHERE (slack_provider IS NOT NULL)"},
      {"revocation_idx",
       "CREATE INDEX #{@t}_revocation_idx ON #{rel} USING btree (tenant_id, provider, connect_id, chat_id) WHERE (state = 'active'::text)"},
      {"shadow_idx",
       "CREATE INDEX #{@t}_shadow_idx ON #{rel} USING btree (tenant_id, provider, connect_id, chat_id, authority_generation, project_id, kind, lower(btrim(COALESCE((payload ->> 'subject'::text), ''::text)))) WHERE (state = 'active'::text)"},
      {"recent_idx",
       "CREATE INDEX #{@t}_recent_idx ON #{rel} USING btree (tenant_id, provider, connect_id, chat_id, authority_generation, project_id, updated_at DESC, entry_id DESC) WHERE (state = 'active'::text)"},
      {"search_idx",
       "CREATE INDEX #{@t}_search_idx ON #{rel} USING gin (search_terms) WITH (fastupdate=off) WHERE (state = 'active'::text)"}
    ]

    for {suffix, expected_def} <- expected_indexes, name = "#{@t}_#{suffix}" do
      case repo().query!(
             "SELECT i.indisvalid AND i.indisready, pg_get_indexdef(i.indexrelid) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE i.indrelid = '#{@t}'::regclass AND c.relname = $1",
             [name]
           ).rows do
        [[true, defn]] ->
          unless norm(defn) == expected_def, do: raise("#{name} incompatible: #{defn}")

        other ->
          raise "#{name} invalid: #{inspect(other)}"
      end
    end
  end
end
