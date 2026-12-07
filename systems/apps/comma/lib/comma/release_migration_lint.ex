defmodule Comma.ReleaseMigrationLint do
  @moduledoc """
  Static index rules for new Postgres migrations.

  The rules apply to migrations at or after
  `Comma.ReleaseManifestV2.guarded_since_version/0`. Earlier migrations are
  read only as history (which indexes and tables exist). The rules read the
  `up`/`change` side of each migration, in Ecto DSL (`create index(...)`) and
  in SQL (`CREATE INDEX ...` in `execute/1` or `repo().query!/2`):

    * `concurrent_index_required`: an index on a table that the same
      migration does not create uses `CONCURRENTLY` (`concurrently: true`) in
      a migration with `@disable_ddl_transaction true`.
    * `gin_explicit_fastupdate`: a GIN index states `WITH (fastupdate = ...)`.
    * `no_duplicate_gin_column`: after the migration, no other GIN index on the
      table covers a column of a GIN index the migration creates.
    * `no_gin_low_cardinality_or_split_part`: a GIN index has no
      deployment-constant column (`writer_generation`) and no `split_part(...)`
      expression.

  A comment `# migration-lint:allow(<rule>): <reason>` in the migration file
  waives that rule for the file. The reason is required.

  The rules are text rules over the migration source, not a SQL parser. They
  see literal SQL and module-attribute interpolation (`\#{@name}`), not SQL
  built from other runtime values.
  """

  @rules ~w(concurrent_index_required gin_explicit_fastupdate no_duplicate_gin_column no_gin_low_cardinality_or_split_part)
  @gin_constant_columns ~w(writer_generation)
  @systems_root Path.expand("../../../..", __DIR__)

  def rules, do: @rules

  @doc """
  Violations in the Postgres migrations of the repository checkout.
  """
  def violations do
    Comma.ReleaseManifestV2.source_inventory()
    |> Enum.filter(&(&1["store"] == "postgres" and String.starts_with?(&1["source"], "systems/")))
    |> Enum.map(fn step ->
      path = Path.join(Path.dirname(@systems_root), step["source"])
      Map.put(step, "text", File.read!(path))
    end)
    |> violations()
  end

  @doc """
  Violations in `migrations`, a list of maps with `"id"`, `"version"`, and the
  migration source `"text"`.
  """
  def violations(migrations) when is_list(migrations) do
    cutoff = Comma.ReleaseManifestV2.guarded_since_version()

    migrations
    |> Enum.sort_by(&{&1["version"], &1["id"]})
    |> Enum.reduce({%{}, []}, fn migration, {indexes, found} ->
      statements = statements(migration["text"])
      after_migration = Enum.reduce(statements, indexes, &apply_statement/2)

      found =
        if migration["version"] >= cutoff do
          found ++ check(migration, statements, after_migration)
        else
          found
        end

      {after_migration, found}
    end)
    |> elem(1)
  end

  defp check(migration, statements, indexes) do
    text = migration["text"]
    waived = waivers(text)
    no_transaction? = String.contains?(text, "@disable_ddl_transaction true")
    created_tables = for {:create_table, table} <- statements, into: MapSet.new(), do: table

    for {:create_index, index} <- statements,
        rule <- index_violations(index, no_transaction?, created_tables, indexes),
        rule not in waived do
      %{id: migration["id"], rule: rule, index: index.name, table: index.table}
    end
  end

  defp index_violations(index, no_transaction?, created_tables, indexes) do
    gin? = index.using == "gin"

    [
      {"concurrent_index_required",
       not MapSet.member?(created_tables, index.table) and
         not (index.concurrently and no_transaction?)},
      {"gin_explicit_fastupdate", gin? and not (index.with =~ ~r/fastupdate\s*=/i)},
      {"no_duplicate_gin_column", gin? and duplicate_gin_column?(index, indexes)},
      {"no_gin_low_cardinality_or_split_part",
       gin? and
         Enum.any?(index.elements, fn element ->
           element =~ ~r/split_part\s*\(/i or bare_column(element) in @gin_constant_columns
         end)}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp duplicate_gin_column?(index, indexes) do
    columns = gin_columns(index)

    Map.has_key?(indexes, index.name) and
      Enum.any?(indexes, fn {name, other} ->
        name != index.name and other.table == index.table and other.using == "gin" and
          not MapSet.disjoint?(columns, gin_columns(other))
      end)
  end

  defp gin_columns(index) do
    index.elements |> Enum.map(&bare_column/1) |> Enum.reject(&is_nil/1) |> MapSet.new()
  end

  # `short_grams` or `name gin_trgm_ops` names a column; an expression does not.
  defp bare_column(element) do
    case Regex.run(~r/^"?([a-z_][a-z0-9_]*)"?(\s+[a-z_][a-z0-9_]*)?$/i, String.trim(element)) do
      [_, column | _] -> String.downcase(column)
      nil -> nil
    end
  end

  defp apply_statement({:create_index, index}, indexes), do: Map.put(indexes, index.name, index)
  defp apply_statement({:drop_index, name}, indexes), do: Map.delete(indexes, name)
  defp apply_statement({:create_table, _table}, indexes), do: indexes

  defp waivers(text) do
    for [rule] <-
          Regex.scan(~r/#\s*migration-lint:allow\(([a-z_]+)\):[ \t]*\S/, text,
            capture: :all_but_first
          ),
        into: MapSet.new(),
        do: rule
  end

  # Index and table statements of the migration's `up`/`change` side, in
  # source order.
  defp statements(text) do
    body = text |> forward_source() |> interpolate_attributes(text)

    (sql_statements(body) ++ dsl_statements(body))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp sql_statements(body) do
    create_index =
      for [{offset, _} | _] = match <-
            Regex.scan(
              ~r/\bCREATE\s+(UNIQUE\s+)?INDEX\s+(CONCURRENTLY\s+)?(?:IF\s+NOT\s+EXISTS\s+)?(?:(?!ON\b)("?[\w.]+"?)\s+)?ON\s+(?:ONLY\s+)?("?[\w.]+"?)\s*(?:USING\s+(\w+)\s*)?\(/i,
              body,
              return: :index
            ) do
        [_, _unique, concurrently, name, table, using] =
          Enum.map(match ++ List.duplicate({-1, 0}, 6 - length(match)), &capture(body, &1))

        {_offset, length} = hd(match)
        {columns, rest} = balanced(body, offset + length)
        tail = rest |> String.split(~r/["`;]/, parts: 2) |> hd()

        with_clause =
          case Regex.run(~r/\bWITH\s*\(([^)]*)\)/i, tail) do
            [_, options] -> options
            nil -> ""
          end

        {offset,
         {:create_index,
          %{
            name: identifier(name) || "#{identifier(table)}_unnamed_#{offset}",
            table: identifier(table),
            concurrently: concurrently != "",
            using: String.downcase(using || "btree"),
            elements: split_top_level(columns),
            with: with_clause
          }}}
      end

    drop_index =
      for [{offset, _}, name] <-
            Regex.scan(
              ~r/\bDROP\s+INDEX\s+(?:CONCURRENTLY\s+)?(?:IF\s+EXISTS\s+)?("?[\w.]+"?)/i,
              body,
              return: :index
            ) do
        {offset, {:drop_index, identifier(capture(body, name))}}
      end

    create_table =
      for [{offset, _}, table] <-
            Regex.scan(
              ~r/\bCREATE\s+(?:UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?("?[\w.]+"?)/i,
              body,
              return: :index
            ) do
        {offset, {:create_table, identifier(capture(body, table))}}
      end

    create_index ++ drop_index ++ create_table
  end

  defp dsl_statements(body) do
    indexes =
      for [{offset, length}, {action_offset, action_length}] <-
            Regex.scan(
              ~r/\b(create|create_if_not_exists|drop|drop_if_exists)\s*\(?\s*(?:unique_)?index\(/,
              body,
              return: :index
            ) do
        action = binary_part(body, action_offset, action_length)
        {arguments, _rest} = balanced(body, offset + length)
        dsl_index(offset, action, arguments)
      end

    tables =
      for [{offset, _}, table] <-
            Regex.scan(
              ~r/\bcreate(?:_if_not_exists)?\s*\(?\s*table\(\s*:?"?(\w+)/,
              body,
              return: :index
            ) do
        {offset, {:create_table, capture(body, table)}}
      end

    Enum.reject(indexes, &is_nil/1) ++ tables
  end

  defp dsl_index(offset, action, arguments) do
    case Regex.run(~r/^\s*:?"?(\w+)"?\s*,\s*\[([^\]]*)\](.*)$/s, arguments) do
      [_, table, columns, options] ->
        elements =
          columns
          |> split_top_level()
          |> Enum.map(&(&1 |> String.trim_leading(":") |> String.trim("\"")))

        name =
          case Regex.run(~r/\bname:\s*:?"?(\w+)/, options) do
            [_, name] -> name
            nil -> "#{table}_#{Enum.join(elements, "_")}_index"
          end

        statement =
          if String.starts_with?(action, "drop") do
            {:drop_index, name}
          else
            using =
              case Regex.run(~r/\busing:\s*:?"?(\w+)/, options) do
                [_, using] -> String.downcase(using)
                nil -> "btree"
              end

            {:create_index,
             %{
               name: name,
               table: table,
               concurrently: options =~ ~r/\bconcurrently:\s*true/,
               using: using,
               elements: elements,
               with: options
             }}
          end

        {offset, statement}

      nil ->
        nil
    end
  end

  # Drop comments and the `down` function: its statements reverse the
  # migration and are not part of the state it leaves.
  defp forward_source(text) do
    text
    |> String.split("\n")
    |> Enum.map(fn line ->
      line |> String.replace(~r/#(?!\{).*$/, "") |> String.replace(~r/--.*$/, "")
    end)
    |> drop_down_function([])
    |> Enum.join("\n")
  end

  defp drop_down_function([], kept), do: Enum.reverse(kept)

  defp drop_down_function([line | rest], kept) do
    case Regex.run(~r/^(\s*)def\s+down\b/, line) do
      [_, indent] ->
        rest
        |> Enum.drop_while(&(String.trim(&1) == "" or deeper?(&1, indent)))
        |> then(fn
          [ending | after_down] when ending == indent <> "end" -> after_down
          remaining -> remaining
        end)
        |> drop_down_function(kept)

      nil ->
        drop_down_function(rest, [line | kept])
    end
  end

  defp deeper?(line, indent) do
    String.starts_with?(line, indent <> " ") and String.trim(line) != ""
  end

  defp interpolate_attributes(body, text) do
    attributes =
      for [name, value] <-
            Regex.scan(~r/^\s*@(\w+)\s+"([^"#]*)"\s*$/m, text, capture: :all_but_first),
          into: %{},
          do: {name, value}

    Regex.replace(~r/#\{@(\w+)\}/, body, fn whole, name -> Map.get(attributes, name, whole) end)
  end

  # The text inside the parenthesis that opens just before `start`, and the
  # text after its closing parenthesis.
  defp balanced(body, start) do
    rest = binary_part(body, start, byte_size(body) - start)
    balanced(rest, 1, 0, rest)
  end

  defp balanced(<<")", tail::binary>>, 1, length, rest),
    do: {binary_part(rest, 0, length), tail}

  defp balanced(<<")", tail::binary>>, depth, length, rest),
    do: balanced(tail, depth - 1, length + 1, rest)

  defp balanced(<<"(", tail::binary>>, depth, length, rest),
    do: balanced(tail, depth + 1, length + 1, rest)

  defp balanced(<<_byte, tail::binary>>, depth, length, rest),
    do: balanced(tail, depth, length + 1, rest)

  defp balanced(<<>>, _depth, _length, rest), do: {rest, ""}

  defp split_top_level(text) do
    {parts, current, _depth} =
      for <<char <- text>>, reduce: {[], [], 0} do
        {parts, current, 0} when char == ?, -> {[current | parts], [], 0}
        {parts, current, depth} when char == ?( -> {parts, [char | current], depth + 1}
        {parts, current, depth} when char == ?) -> {parts, [char | current], depth - 1}
        {parts, current, depth} -> {parts, [char | current], depth}
      end

    [current | parts]
    |> Enum.map(&(&1 |> Enum.reverse() |> List.to_string() |> String.trim()))
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
  end

  defp capture(_body, {-1, _length}), do: ""
  defp capture(body, {offset, length}), do: binary_part(body, offset, length)

  defp identifier(""), do: nil

  defp identifier(name) do
    name |> String.split(".") |> List.last() |> String.trim("\"") |> String.downcase()
  end
end
