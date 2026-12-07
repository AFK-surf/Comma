defmodule SalixAgent.SkillFrontmatter do
  @moduledoc """
  Parses the small SKILL.md frontmatter subset used for catalog metadata.

  This intentionally accepts only top-level scalar fields plus simple block
  values for name, description, and summary.
  """

  @doc "Parse the small SKILL.md frontmatter subset Salix needs for catalog metadata."
  @spec parse(binary()) :: map()
  def parse(content) when is_binary(content) do
    with {:ok, lines} <- frontmatter_lines(content) do
      parse_lines(lines, %{})
    else
      _ -> %{}
    end
  end

  def parse(_content), do: %{}

  @valid_roles ~w(router worker)
  @valid_workspace_capabilities %{
    "local_computers" => :local_computers,
    "cft_swarms" => :cft_swarms,
    "team_admin" => :team_admin
  }

  @doc "Validate activation and return catalog metadata for SKILL.md."
  def metadata(content, defaults \\ %{}) do
    fields = Map.merge(defaults, parse(content))
    activation = fields["activation"] || "regular"
    body = body(content)

    cond do
      activation not in ["regular", "per-message"] ->
        {:error, "activation must be regular or per-message"}

      activation == "per-message" and
          Enum.any?(["name", "description"], &(String.trim(fields[&1] || "") == "")) ->
        {:error, "miniskills require a name and description"}

      true ->
        {:ok,
         fields
         |> Map.put("activation", activation)
         |> Map.put("instruction_bytes", byte_size(body))}
    end
  end

  @doc """
  Strictly parse and validate `roles` metadata for shipped built-in skills.

  Kept separate from `metadata/2` so custom user/Group skills with arbitrary
  frontmatter fields remain accepted by `SkillStore`.
  """
  @spec parse_builtin_roles(term()) :: {:ok, [String.t()] | nil} | {:error, String.t()}
  def parse_builtin_roles(nil), do: {:ok, nil}
  def parse_builtin_roles(""), do: {:ok, nil}

  def parse_builtin_roles(roles) when is_list(roles) do
    normalized =
      roles
      |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if normalized != [] and Enum.all?(normalized, &(&1 in @valid_roles)) do
      {:ok, normalized}
    else
      {:error, "roles must be a comma-separated list of router or worker"}
    end
  end

  def parse_builtin_roles(raw) when is_binary(raw) do
    raw
    |> String.trim()
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.split(",", trim: true)
    |> Enum.map(&scalar/1)
    |> parse_builtin_roles()
  end

  def parse_builtin_roles(_),
    do: {:error, "roles must be a comma-separated list of router or worker"}

  @doc """
  Strictly parse and validate `workspace_capability` metadata for shipped built-in skills.
  """
  @spec parse_builtin_workspace_capability(term()) :: {:ok, atom() | nil} | {:error, String.t()}
  def parse_builtin_workspace_capability(nil), do: {:ok, nil}
  def parse_builtin_workspace_capability(""), do: {:ok, nil}

  def parse_builtin_workspace_capability(raw) when is_binary(raw) do
    normalized = raw |> scalar() |> String.downcase()

    case Map.fetch(@valid_workspace_capabilities, normalized) do
      {:ok, capability} ->
        {:ok, capability}

      :error ->
        {:error, "workspace_capability must be one of: local_computers, cft_swarms, team_admin"}
    end
  end

  def parse_builtin_workspace_capability(_),
    do: {:error, "workspace_capability must be one of: local_computers, cft_swarms, team_admin"}

  def body(content) do
    case Regex.run(~r/\A---\r?\n.*?\r?\n---(?:\r?\n|\z)(.*)\z/s, content) do
      [_, body] -> body
      _ -> content
    end
  end

  defp frontmatter_lines(content) do
    # Byte-mode \R also matches 0x85, a continuation byte in UTF-8 text such as 腿.
    lines = String.split(content, ~r/\r\n|\n|\r/, trim: false)

    case lines do
      ["---" | rest] -> {:ok, Enum.take_while(rest, &(&1 != "---"))}
      _ -> {:error, :missing_frontmatter}
    end
  end

  defp parse_lines([], acc), do: acc

  defp parse_lines([line | rest], acc) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        parse_lines(rest, acc)

      String.starts_with?(line, " ") ->
        parse_lines(rest, acc)

      true ->
        case String.split(line, ":", parts: 2) do
          [key, raw_value] ->
            key = key |> String.trim() |> String.downcase()
            value = String.trim(raw_value)

            cond do
              value in ["|", "|-", "|+", ">", ">-", ">+"] ->
                {block, rest} = take_indented(rest)
                joiner = if String.starts_with?(value, "|"), do: "\n", else: " "
                parse_lines(rest, maybe_put(acc, key, Enum.join(block, joiner)))

              value == "" ->
                {_nested, rest} = take_indented(rest)
                parse_lines(rest, if(key == "activation", do: Map.put(acc, key, ""), else: acc))

              true ->
                parse_lines(rest, maybe_put(acc, key, scalar(value)))
            end

          _ ->
            parse_lines(rest, acc)
        end
    end
  end

  defp take_indented(lines) do
    {block, rest} =
      Enum.split_while(lines, fn line ->
        String.trim(line) == "" or String.starts_with?(line, " ")
      end)

    {block |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")), rest}
  end

  defp maybe_put(acc, key, value)
       when key in [
              "name",
              "description",
              "summary",
              "prompt_summary",
              "activation",
              "roles",
              "workspace_capability"
            ] and
              value != "",
       do: Map.put(acc, key, value)

  defp maybe_put(acc, _key, _value), do: acc

  defp scalar(value) do
    value = String.trim(value)

    cond do
      String.starts_with?(value, "\"") and String.ends_with?(value, "\"") and
          String.length(value) >= 2 ->
        String.slice(value, 1..-2//1)

      String.starts_with?(value, "'") and String.ends_with?(value, "'") and
          String.length(value) >= 2 ->
        String.slice(value, 1..-2//1)

      true ->
        value
    end
  end
end
