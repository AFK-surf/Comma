defmodule SalixStore.CodingSandboxes.GitHubACL do
  @moduledoc false

  @empty %{"repos" => %{}, "push_refs" => []}
  @graphql ~w(off gh all)
  @keys ~w(repos push_refs repo_push_refs user graphql anonymous)
  @owner ~r/\A[A-Za-z0-9-]{1,39}\z/
  @name ~r/\A[A-Za-z0-9_.-]{1,100}\z/
  @ref ~r/\Arefs\/[A-Za-z0-9!"#$%&'()*+,\-.\/;<=>\]_`{|}]*\z/

  def empty, do: @empty

  def fragment(%{"github_acl" => acl}), do: acl

  def fragment(%{"repo" => %{"owner" => owner, "name" => name, "branch" => branch}}) do
    %{
      "repos" => %{String.downcase(owner <> "/" <> name) => "write"},
      "push_refs" => ["refs/heads/" <> branch]
    }
  end

  def fragment(_), do: false

  def validate(false), do: {:ok, false}

  def validate(acl) when is_map(acl) do
    repos = Map.get(acl, "repos", %{})
    refs = Map.get(acl, "repo_push_refs", %{})

    if Map.keys(acl) -- @keys == [] and valid_repos?(repos, &(&1 in ~w(read write))) and
         valid_repos?(refs, &valid_refs?/1) and
         valid_refs?(Map.get(acl, "push_refs", [])) and
         is_boolean(Map.get(acl, "user", false)) and
         Map.get(acl, "graphql", "gh") in @graphql and
         is_boolean(Map.get(acl, "anonymous", true)) do
      {:ok,
       acl |> Map.put("repos", lower_keys(repos)) |> Map.put("repo_push_refs", lower_keys(refs))}
    else
      {:error, "Invalid GitHub ACL. Check repository names, ref globs and access options."}
    end
  end

  defp lower_keys(map), do: Map.new(map, fn {key, value} -> {String.downcase(key), value} end)

  defp valid_repos?(map, valid_value?) when is_map(map) and map_size(map) <= 64 do
    Enum.all?(map, fn {key, value} -> valid_repo?(key) and valid_value?.(value) end) and
      map_size(lower_keys(map)) == map_size(map)
  end

  defp valid_repos?(_, _), do: false

  defp valid_repo?(repo) when is_binary(repo) do
    case String.split(repo, "/", parts: 2) do
      [owner, name] ->
        Regex.match?(@owner, owner) and
          (name == "*" or (name not in [".", ".."] and Regex.match?(@name, name)))

      _ ->
        false
    end
  end

  defp valid_repo?(_), do: false

  defp valid_refs?(refs) when is_list(refs) and length(refs) <= 16 do
    Enum.all?(refs, fn ref ->
      is_binary(ref) and byte_size(ref) <= 255 and Regex.match?(@ref, ref) and
        not String.contains?(ref, ["..", "//"]) and not String.ends_with?(ref, "/") and
        Enum.all?(String.split(ref, "/"), &(&1 == "**" or not String.contains?(&1, "**")))
    end)
  end

  defp valid_refs?(_), do: false

  def merge(acl_list) do
    case Enum.reject(acl_list, &(&1 == false)) do
      [] -> empty()
      acls -> combine(acls)
    end
  end

  # L4ES serializes the defaults even when Cue's request omitted them.
  def from_l4es(acl) when is_map(acl) do
    with {:ok, valid} <- validate(acl) do
      grant = merge([valid])

      if grant == Map.put(@empty, "graphql", "gh"),
        do: {:ok, @empty},
        else: {:ok, grant}
    end
  end

  def from_l4es(_), do: :unknown

  def matches_l4es?(grant, actual) do
    from_l4es(grant) == actual and match?({:ok, _}, actual)
  end

  def within_limits?(grant) do
    refs = Map.get(grant, "repo_push_refs", %{})

    map_size(grant["repos"]) <= 64 and map_size(refs) <= 64 and
      Enum.all?(refs, fn {_, globs} -> length(globs) <= 16 end) and
      byte_size(Jason.encode!(grant)) <= 16_384
  end

  # Exact entries take precedence over wildcards within each fragment. Compute
  # the effective rule at every named key before merging across fragments.
  defp combine(acls) do
    {repos, refs} =
      Enum.reduce(repo_keys(acls), {%{}, %{}}, fn key, {repos, refs} ->
        rules = Enum.map(acls, &repo_rule(&1, key, wildcard(key)))

        case for({"write", globs} <- rules, do: globs) do
          [] ->
            if Enum.any?(rules, &match?({"read", _}, &1)),
              do: {Map.put(repos, key, "read"), refs},
              else: {repos, refs}

          writes ->
            globs = List.flatten(writes)
            globs = if "refs/**" in globs, do: ["refs/**"], else: Enum.sort(Enum.uniq(globs))
            {Map.put(repos, key, "write"), Map.put(refs, key, globs)}
        end
      end)

    graphql =
      Enum.find(Enum.reverse(@graphql), fn option ->
        Enum.any?(acls, &(Map.get(&1, "graphql", "gh") == option))
      end)

    %{"repos" => repos, "push_refs" => []}
    |> include("repo_push_refs", refs, %{})
    |> include("user", Enum.any?(acls, &(&1["user"] == true)), false)
    |> include("graphql", graphql, if(map_size(repos) == 0, do: nil, else: "gh"))
    |> include("anonymous", Enum.any?(acls, &Map.get(&1, "anonymous", true)), true)
  end

  defp repo_keys(acls) do
    acls
    |> Enum.flat_map(&(Map.keys(&1["repos"]) ++ Map.keys(Map.get(&1, "repo_push_refs", %{}))))
    |> Enum.uniq()
  end

  defp wildcard(key), do: hd(String.split(key, "/", parts: 2)) <> "/*"

  defp repo_rule(acl, key, wildcard) do
    repos = acl["repos"]
    refs = Map.get(acl, "repo_push_refs", %{})

    {repos[key] || repos[wildcard],
     refs[key] || refs[wildcard] || Map.get(acl, "push_refs", ["refs/**"])}
  end

  defp include(map, _key, value, value), do: map
  defp include(map, key, value, _default), do: Map.put(map, key, value)

  def includes?(grant, false) when is_map(grant), do: true
  def includes?(grant, _acl) when grant == @empty, do: false

  def includes?(grant, acl) when is_map(grant) do
    (not Map.get(acl, "user", false) or Map.get(grant, "user", false)) and
      (not Map.get(acl, "anonymous", true) or Map.get(grant, "anonymous", true)) and
      graphql_level(grant) >= graphql_level(acl) and
      Enum.all?(repo_keys([grant, acl]), fn key ->
        wildcard = wildcard(key)
        covers_rule?(repo_rule(grant, key, wildcard), repo_rule(acl, key, wildcard))
      end)
  end

  def includes?(_, _), do: false

  defp graphql_level(acl),
    do: Enum.find_index(@graphql, &(&1 == Map.get(acl, "graphql", "gh")))

  defp covers_rule?(_grant, {nil, _refs}), do: true
  defp covers_rule?({grant, _refs}, {"read", _required}), do: grant in ["read", "write"]

  defp covers_rule?({"write", globs}, {"write", required}),
    do: "refs/**" in globs or required -- globs == []

  defp covers_rule?(_grant, _required), do: false
end
