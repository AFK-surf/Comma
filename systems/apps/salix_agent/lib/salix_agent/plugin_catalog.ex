defmodule SalixAgent.PluginCatalog do
  @moduledoc """
  The product plugin catalog of a Group, as a Router sees it: which product
  plugins its Workspace installed and which it can still install with
  `plugin.request_install`.

  The product (`:plugin_install_adapter_mod`, `CommaWeb.PluginInstallTools`)
  owns what "installed" means. Salix enablement alone does not: some plugins
  are `default_enabled` in Salix but not installed in the Workspace. The
  adapter answers through its optional `router_catalog/1`. Without an adapter,
  or with one that has no catalog, there is no catalog (`:unavailable`) and
  the features that use it do nothing.

  Each entry is a map with `"id"`, `"name"`, `"summary"` (one line),
  `"install_when"` (the requests its card answers, installed or not, or `""`),
  `"device_local"` (it installs on the member's own computer) and `"mcp_ids"`
  (the built-in MCP definitions it binds).
  """

  require Logger

  @type entry :: %{optional(String.t()) => term()}
  @type t :: %{required(String.t()) => [entry()]}

  @doc """
  `{:ok, %{"installed" => entries, "uninstalled" => entries}}` for the Group,
  or `:unavailable`. A failed read is `:unavailable` too; it never raises.
  """
  @spec fetch(String.t() | nil, String.t() | nil) :: {:ok, t()} | :unavailable
  def fetch(tenant_id, group_id) do
    with true <- text?(tenant_id) and text?(group_id),
         mod when not is_nil(mod) <- adapter(),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :router_catalog, 1),
         {:ok, %{"installed" => installed, "uninstalled" => uninstalled}}
         when is_list(installed) and is_list(uninstalled) <-
           mod.router_catalog(%{tenant_id: tenant_id, group_id: group_id}) do
      {:ok,
       %{
         "installed" =>
           installed |> Enum.map(&entry/1) |> Enum.reject(&is_nil/1) |> Enum.sort_by(& &1["id"]),
         "uninstalled" =>
           uninstalled
           |> Enum.map(&entry/1)
           |> Enum.reject(&is_nil/1)
           |> Enum.sort_by(& &1["id"])
       }}
    else
      # A Group with no product Workspace (a Salix-only or CFT Group).
      {:error, :not_found} ->
        :unavailable

      {:error, reason} ->
        Logger.warning("plugin catalog read failed: #{inspect(reason)}")
        :unavailable

      _no_catalog ->
        :unavailable
    end
  rescue
    error ->
      Logger.warning("plugin catalog read failed: #{Exception.message(error)}")
      :unavailable
  catch
    :exit, reason ->
      Logger.warning("plugin catalog read failed: #{inspect(reason)}")
      :unavailable
  end

  @doc "Whether this round's Router can ask for an install (`plugin.request_install`)."
  @spec request_install_available?(String.t() | nil, map() | nil) :: boolean()
  def request_install_available?("router", %{"tools" => tools} = disclosure)
      when is_list(tools) do
    disclosure["guest_policy"] != "restricted" and
      Enum.any?(tools, &match?(%{"name" => "plugin.request_install", "callable" => true}, &1))
  end

  def request_install_available?(_role, _disclosure), do: false

  @doc """
  A URL in the form used to compare MCP server addresses: lower-case scheme
  and host, no default port, no query or fragment, no trailing `/`. Nil for
  a value that is not an absolute http(s) URL.
  """
  @spec normalize_url(term()) :: String.t() | nil
  def normalize_url(value) when is_binary(value) do
    case URI.parse(String.trim(value)) do
      %URI{scheme: scheme, host: host} = uri
      when is_binary(scheme) and is_binary(host) and host != "" ->
        scheme = String.downcase(scheme)

        if scheme in ["http", "https"] do
          port =
            case {scheme, uri.port} do
              {"http", 80} -> ""
              {"https", 443} -> ""
              {_scheme, nil} -> ""
              {_scheme, port} -> ":#{port}"
            end

          path = (uri.path || "") |> String.trim_trailing("/")
          scheme <> "://" <> String.downcase(host) <> port <> path
        end

      _other ->
        nil
    end
  end

  def normalize_url(_value), do: nil

  defp entry(%{"id" => id} = entry) when is_binary(id) and id != "" do
    %{
      "id" => id,
      "name" => text(entry["name"], id),
      "summary" => text(entry["summary"], ""),
      "install_when" => text(entry["install_when"], ""),
      "device_local" => entry["device_local"] == true,
      "mcp_ids" => entry["mcp_ids"] |> List.wrap() |> Enum.filter(&text?/1)
    }
  end

  defp entry(_entry), do: nil

  defp adapter, do: SystemsRuntime.get_env(:salix_agent, :plugin_install_adapter_mod)

  defp text(value, fallback) when is_binary(value) do
    case String.trim(value) do
      "" -> fallback
      clean -> clean
    end
  end

  defp text(_value, fallback), do: fallback

  defp text?(value), do: is_binary(value) and String.trim(value) != ""
end
