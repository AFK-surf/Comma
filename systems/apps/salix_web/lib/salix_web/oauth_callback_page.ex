defmodule SalixWeb.OAuthCallbackPage do
  @moduledoc """
  Terminal browser page for every Salix authorization callback that has no
  `redirect_after` (Figma `P0HbtMUd3lTy0FcGn0ojxT`, node `1618:14595`).

  The page is self-contained: logos are the Figma exports under
  `priv/oauth_callback`, inlined at compile time.
  """

  @asset_dir Path.expand("../../priv/oauth_callback", __DIR__)

  # provider key => display name; each key has a `<key>.svg` export.
  @providers %{
    "github" => "GitHub",
    "google" => "Google Workspace",
    "linear" => "Linear",
    "notion" => "Notion",
    "slack" => "Slack"
  }

  # Providers with a canonical product display name but no standalone SVG tile.
  @provider_display_names %{
    "feishu" => "Feishu",
    "lark" => "Lark"
  }

  # Remote MCP servers with a branded logo, matched by the resource server's
  # host (the domain or any subdomain), never by the user-chosen alias.
  # Logos are the vendors' published brand marks.
  @mcp_brands %{"posthog.com" => "posthog", "stripe.com" => "stripe"}
  @mcp_brand_names %{"posthog" => "PostHog", "stripe" => "Stripe"}

  # Second-level labels under a country code (`example.co.uk`).
  @second_level_labels ~w(ac co com edu gov net or org)

  @svgs (for name <-
               ["comma", "arrow", "failed", "mcp" | Map.keys(@providers)] ++
                 Map.values(@mcp_brands),
             into: %{} do
           path = Path.join(@asset_dir, name <> ".svg")
           @external_resource path
           {name, File.read!(path)}
         end)

  @style "html,body{margin:0;height:100%;background:#fcfcfd;" <>
           ~s(font-family:"Inter Variable",Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;) <>
           "-webkit-font-smoothing:antialiased}" <>
           "body{display:flex;align-items:center;justify-content:center}" <>
           "main{display:flex;flex-direction:column;align-items:center;gap:24px;" <>
           "box-sizing:border-box;width:100%;max-width:514px;padding:0 16px 40px;text-align:center}" <>
           ".logos{display:flex;align-items:center;gap:16px}" <>
           ".tile{position:relative;box-sizing:border-box;width:56px;height:56px;overflow:hidden;" <>
           "border:1px solid #dfe0e2;border-radius:11.667px;background:#fff;" <>
           "box-shadow:0 1px 2px rgba(16,24,40,.05)}" <>
           ".tile.tile-mcp svg{top:8px;left:8px;width:38px;height:38px}" <>
           ".tile svg{position:absolute;top:-1px;left:-1px;width:56px;height:56px}" <>
           ".logos>svg{display:block;flex:none}" <>
           ".text{display:flex;flex-direction:column;gap:4px;width:100%;overflow-wrap:anywhere}" <>
           "h1{margin:0;font-size:20px;font-weight:500;line-height:30px;letter-spacing:-.2px;color:#1b1c1d}" <>
           "p{margin:0;font-size:16px;font-weight:400;line-height:24px;letter-spacing:-.16px;color:#5b5e62}" <>
           ".account{margin-top:8px;padding:10px 14px;border:1px solid #dfe0e2;border-radius:8px;" <>
           "background:#fff;font-size:14px;line-height:20px;color:#1b1c1d}" <>
           ".account code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:13px;color:#5b5e62}"

  @doc """
  Renders the page. `service` is a provider key or a user-chosen alias; only a
  known provider key gets its logo and product name. A non-nil `error_message`
  renders the failure state. An optional `account_summary` map (`name` /
  `open_id`) displays the connected account identity on success so the member
  can verify the right account was linked.
  """
  @spec render(String.t(), String.t() | nil, map() | nil) :: String.t()
  def render(service, error_message \\ nil, account_summary \\ nil) do
    key = service |> to_string() |> String.trim() |> String.downcase()

    name =
      Map.get(@providers, key) ||
        Map.get(@provider_display_names, key) ||
        String.trim(to_string(service))

    render_page(name, key, error_message, "Successfully connected to ", account_summary)
  end

  @doc """
  Renders an MCP connection without treating its user-chosen name as a provider key.
  A name that only repeats the server's host (`api.mobbin.com`, or its alias
  `api-mobbin-com`) shows the host's brand name (`Mobbin`) instead.
  A `resource_server_url` on a branded host (`@mcp_brands`) shows that vendor's
  logo; any other server shows the generic MCP asset, the supplied export from
  Figma node `1620:14762`.
  """
  @spec render_mcp(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def render_mcp(service, error_message \\ nil, resource_server_url \\ nil) do
    host = mcp_host(resource_server_url)
    brand = mcp_brand(host)
    name = mcp_name(service |> to_string() |> String.trim(), host, brand)
    render_page(name, {:mcp, brand}, error_message)
  end

  @doc """
  The page a saved secret ends on: it names the credential by its alias, since a
  secret connects no provider account.
  """
  @spec render_secret_saved(String.t()) :: String.t()
  def render_secret_saved(alias_name) do
    render_page(String.trim(to_string(alias_name)), nil, nil, "Saved ")
  end

  @doc """
  The page where a person types in a secret for `alias_name`. It posts to its own
  path: one value, or with `fields` (`[%{"name", "label", "secret", "optional"}]`) one
  labelled input each, required unless the field is optional, posted together
  as `fields[<name>]`.
  """
  @spec render_secret_form(String.t(), String.t(), [map()]) :: String.t()
  def render_secret_form(state, alias_name, fields \\ []) do
    heading = "Add " <> alias_name

    {note, inputs} =
      case fields do
        [] ->
          {"Comma keeps this value and gives it only to commands that use it. It does not go through the chat.",
           ~s(<input type="password" name="value" aria-label="Value" required autofocus>)}

        fields ->
          {"Comma keeps these values and gives them only to commands that use them. They do not go through the chat.",
           fields |> Enum.with_index() |> Enum.map_join(&secret_field/1)}
      end

    ~s(<!doctype html><html lang="en"><head><meta charset="utf-8"><title>) <>
      escape(heading) <>
      ~s(</title><meta name="viewport" content="width=device-width,initial-scale=1"><style>) <>
      @style <>
      "form{display:flex;flex-direction:column;gap:12px;width:100%}" <>
      "label{display:flex;flex-direction:column;gap:6px;text-align:left;font-size:14px;font-weight:500;color:#1b1c1d}" <>
      "input:not([type=hidden]){box-sizing:border-box;width:100%;height:40px;padding:0 12px;font-size:14px;" <>
      "border:1px solid #dfe0e2;border-radius:8px;background:#fff;color:#1b1c1d}" <>
      "button{height:40px;font-size:14px;font-weight:500;color:#fff;background:#1b1c1d;border:0;border-radius:8px;cursor:pointer}" <>
      ~s(</style></head><body><main><div class="text"><h1>) <>
      escape(heading) <>
      "</h1><p>" <>
      note <>
      "</p></div>" <>
      ~s(<form method="post" action="/v1/oauth/secret/callback" autocomplete="off">) <>
      ~s(<input type="hidden" name="state" value=") <>
      escape(state) <>
      ~s(">) <>
      inputs <>
      "<button>Save</button></form></main></body></html>"
  end

  # A secret field is typed unseen; any other is shown as it is typed.
  defp secret_field({field, index}) do
    type = if field["secret"] == false, do: "text", else: "password"

    "<label>" <>
      escape(field["label"] || field["name"]) <>
      ~s(<input type="#{type}" name="fields[) <>
      escape(field["name"]) <>
      ~s(]") <>
      if(field["optional"] == true, do: "", else: " required") <>
      if(index == 0, do: " autofocus", else: "") <> "></label>"
  end

  defp mcp_host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  defp mcp_host(_url), do: nil

  defp mcp_brand(nil), do: nil

  defp mcp_brand(host) do
    Enum.find_value(@mcp_brands, fn {domain, logo} ->
      if host == domain or String.ends_with?(host, "." <> domain), do: logo
    end)
  end

  defp mcp_name("", nil, _brand), do: "remote MCP"
  defp mcp_name(name, nil, _brand), do: name

  defp mcp_name(name, host, brand) do
    if name == "" or String.downcase(name) == host or slug(name) == slug(host),
      do: Map.get(@mcp_brand_names, brand) || host_name(host),
      else: name
  end

  # `api.mobbin.com` => `Mobbin`; an IP address or a single label stays as it is.
  defp host_name(host) do
    labels = String.split(host, ".", trim: true)

    label =
      case Enum.reverse(labels) do
        [tld, second, third | _] when byte_size(tld) == 2 and second in @second_level_labels ->
          third

        [tld, second | _] ->
          if String.match?(tld, ~r/^[a-z]{2,}$/), do: second

        _ ->
          nil
      end

    case label do
      <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest
      _ -> host
    end
  end

  defp slug(value),
    do: value |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")

  defp render_page(
         name,
         key,
         error_message,
         success \\ "Successfully connected to ",
         account_summary \\ nil
       ) do
    {heading, body} =
      if error_message,
        do: {"Authorization failed", error_message},
        else: {success <> name, "You can close this window now."}

    account_html =
      if is_nil(error_message),
        do: render_account_summary(account_summary),
        else: ""

    ~s(<!doctype html><html lang="en"><head><meta charset="utf-8"><title>) <>
      escape(heading) <>
      ~s(</title><meta name="viewport" content="width=device-width,initial-scale=1"><style>) <>
      @style <>
      ~s(</style></head><body><main><div class="logos">) <>
      logos(key, if(error_message, do: "failed", else: "arrow")) <>
      ~s(</div><div class="text"><h1>) <>
      escape(heading) <>
      "</h1>" <>
      account_html <>
      "<p>" <>
      escape(body) <>
      "</p></div></main></body></html>"
  end

  defp render_account_summary(%{} = summary) do
    name = blank_to_nil(summary["name"] || summary[:name] || summary["provider_account_name"])

    open_id =
      blank_to_nil(summary["open_id"] || summary[:open_id] || summary["provider_account_id"])

    alias_name = blank_to_nil(summary["alias"] || summary[:alias])
    workspace_name = blank_to_nil(summary["workspace_name"] || summary[:workspace_name])

    account_label =
      case {name, open_id} do
        {nil, nil} ->
          nil

        {name, nil} ->
          "<strong>" <> escape(name) <> "</strong>"

        {nil, open_id} ->
          "<code>" <> escape(open_id) <> "</code>"

        {name, open_id} ->
          "<strong>" <> escape(name) <> "</strong> (<code>" <> escape(open_id) <> "</code>)"
      end

    target_parts =
      [
        if(workspace_name, do: "workspace <strong>" <> escape(workspace_name) <> "</strong>"),
        if(alias_name, do: "alias <code>" <> escape(alias_name) <> "</code>")
      ]
      |> Enum.reject(&is_nil/1)

    target_suffix =
      case target_parts do
        [] -> ""
        parts -> " · " <> Enum.join(parts, " · ")
      end

    cond do
      account_label ->
        ~s(<p class="account">Connected account: ) <> account_label <> target_suffix <> "</p>"

      target_parts != [] ->
        ~s(<p class="account">Target: ) <> Enum.join(target_parts, " · ") <> "</p>"

      true ->
        ""
    end
  end

  defp render_account_summary(_summary), do: ""

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp logos({:mcp, nil}, link),
    do: tile("comma") <> @svgs[link] <> tile("mcp")

  defp logos({:mcp, brand}, link),
    do: tile("comma") <> @svgs[link] <> tile(brand)

  defp logos(key, link) when is_map_key(@providers, key),
    do: tile("comma") <> @svgs[link] <> tile(key)

  defp logos(_key, _link), do: tile("comma")

  defp tile("mcp"),
    do: ~s(<div class="tile tile-mcp" role="img" aria-label="MCP">) <> @svgs["mcp"] <> "</div>"

  defp tile(name), do: ~s(<div class="tile">) <> @svgs[name] <> "</div>"

  defp escape(value), do: Plug.HTML.html_escape(to_string(value))
end
