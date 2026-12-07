defmodule SalixIM.MemoryWriters do
  @moduledoc """
  The operator's view of who may make a Group's Router change its memory
  (`memory_writers` on the Group record) and who may reach it through its
  Feishu and Lark connects (`inbound_whitelist`, `lead_principals`), for the
  Bridge For Teams Data policy page and the CFT inbound principal sync.

  The setting is written through the group control API
  (`Salix.Control.Groups`); this module reads it with the Group's chat
  connects and finds the people of a connect for the page's person picker
  (`SalixIM.ConnectPeople`).
  """

  alias SalixIM.{ConnectPeople, ProviderConnects}

  @doc "The Group's memory writers and its chat connects."
  @spec overview(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  #
  # A connect list that cannot be read is an error, not an empty list: the CFT
  # inbound principal sync replaces the Group's lists from the connects it
  # names, and must never write them empty because storage failed.
  def overview(tenant_id, group_id) do
    with {:ok, group} <- group(group_id, tenant_id),
         {:ok, connects} <- ProviderConnects.list_group_im_connects(group_id) do
      {:ok,
       %{
         "group_id" => group_id,
         "tenant_id" => tenant_id,
         "memory_writers" => memory_writers_of(group),
         "supervisors" => supervisors_of(group),
         "inbound_whitelist" => inbound_whitelist_of(group),
         "lead_principals" => keys(group["lead_principals"]),
         "department_principals" => keys(group["department_principals"]),
         "strict_governance" => group["strict_governance"] == true,
         "lead_user_ids" => keys(group["lead_user_ids"]),
         "connects" => Enum.map(connects, &connect/1)
       }}
    end
  end

  @doc "People of one connect whose name, email or id matches `query`."
  @spec people(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def people(tenant_id, group_id, connect_id, query) do
    with {:ok, _group} <- group(group_id, tenant_id),
         do: ConnectPeople.search(tenant_id, group_id, connect_id, query)
  end

  @doc """
  Names and emails of up to 50 ids of one connect, asking the provider for
  those the bot has not seen. The page calls it after the overview.
  """
  @spec describe_people(String.t(), String.t(), String.t(), [String.t()]) ::
          {:ok, map()} | {:error, term()}
  def describe_people(tenant_id, group_id, connect_id, ids) when is_list(ids) do
    with {:ok, _group} <- group(group_id, tenant_id),
         {:ok, connect} <- ConnectPeople.connect(tenant_id, group_id, connect_id),
         do: {:ok, ConnectPeople.describe(connect, ids)}
  end

  def describe_people(_tenant_id, _group_id, _connect_id, _ids), do: {:error, :invalid_query}

  @doc "Departments visible in one Feishu or Lark connect's Contacts data range."
  @spec departments(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def departments(tenant_id, group_id, connect_id) do
    with {:ok, _group} <- group(group_id, tenant_id),
         {:ok, connect} <- ConnectPeople.connect(tenant_id, group_id, connect_id) do
      case connect["provider"] do
        "feishu" -> SalixIM.Provider.Feishu.Directory.list_departments(connect)
        "lark" -> SalixIM.Provider.Lark.Directory.list_departments(connect)
        _other -> {:ok, %{"departments" => [], "complete" => true}}
      end
    end
  end

  @doc """
  Deduplicated sorted `open_id`s of members matching `rules` on one Feishu or
  Lark connect. Fails closed when any department expansion or member page fails.
  """
  @spec department_members(String.t(), String.t(), String.t(), [map()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def department_members(tenant_id, group_id, connect_id, rules) when is_list(rules) do
    with {:ok, _group} <- group(group_id, tenant_id),
         {:ok, connect} <- ConnectPeople.connect(tenant_id, group_id, connect_id) do
      case connect["provider"] do
        "feishu" -> SalixIM.Provider.Feishu.Directory.department_member_open_ids(connect, rules)
        "lark" -> SalixIM.Provider.Lark.Directory.department_member_open_ids(connect, rules)
        _other -> {:ok, []}
      end
    end
  end

  def department_members(_tenant_id, _group_id, _connect_id, _rules),
    do: {:error, :invalid_query}

  # As `SalixIM.LarkSuiteInboundGate` reads it: a `"cxo"` Group is restricted
  # even when its record lacks the field.
  defp inbound_whitelist_of(group) do
    %{
      "restricted" => SalixIM.LarkSuiteInboundGate.whitelist_restricted?(group),
      "members" => keys(get_in(group, ["inbound_whitelist", "members"])),
      "deny_external" => SalixIM.LarkSuiteInboundGate.deny_external?(group),
      "departments" => departments_of(group)
    }
  end

  defp departments_of(group) do
    case get_in(group, ["inbound_whitelist", "departments"]) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _other -> []
    end
  end

  defp keys(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp keys(_other), do: []

  # Stored as `ifc.supervisors`, the key's historical name.
  defp supervisors_of(%{"ifc" => %{"supervisors" => keys}}) when is_list(keys), do: keys
  defp supervisors_of(_group), do: []

  defp connect(connect) do
    %{
      "connect_id" => text(connect["connect_id"]),
      "provider" => text(connect["provider"]),
      "name" => text(connect["name"] || connect["workspace_name"])
    }
  end

  # Anyone may until `restricted`, then the principal keys in `writers`.
  defp memory_writers_of(group) do
    case Map.get(group, "memory_writers") do
      %{"restricted" => restricted, "writers" => keys} when is_list(keys) ->
        %{"restricted" => restricted == true, "writers" => Enum.filter(keys, &is_binary/1)}

      _absent ->
        %{"restricted" => false, "writers" => []}
    end
  end

  defp group(group_id, tenant_id) do
    if text(group_id) == "",
      do: {:error, :not_found},
      else: SalixIM.GroupDirectory.get_group(group_id, tenant_id)
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value), do: value |> to_string() |> String.trim()
end
