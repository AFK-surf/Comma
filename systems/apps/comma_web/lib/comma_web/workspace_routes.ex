defmodule CommaWeb.WorkspaceRoutes do
  @moduledoc """
  Require a policy on Workspace routes. A direct route declares a capability in
  Plug's private metadata. A route whose domain operation owns authorization
  declares `workspace_policy: :operation`.
  """

  for method <- [:get, :post, :put, :patch, :delete] do
    defmacro unquote(method)(path, opts \\ [], do: body) do
      scoped? = Module.get_attribute(__CALLER__.module, :workspace_scoped_router) == true
      options = CommaWeb.WorkspaceRoutes.route_options!(path, opts, scoped?)
      method = unquote(method)

      quote do
        Plug.Router.unquote(method)(unquote(path), unquote(options), do: unquote(body))
      end
    end
  end

  @doc false
  def route_options!(path, options, scoped? \\ false)

  # The still.fail integration retains its existing route declarations.
  def route_options!(
        "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/stillfail-" <> _,
        options,
        _scoped?
      ),
      do: options

  def route_options!(
        "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/install",
        options,
        _scoped?
      ),
      do: options

  def route_options!("/v1/comma/workspaces/:workspace_id" <> _ = path, options, _scoped?) do
    enforce_policy!(path, options)
  end

  def route_options!(path, options, true) do
    enforce_policy!(path, options)
  end

  def route_options!(_path, options, false), do: options

  defp enforce_policy!(path, options) do
    case Keyword.pop(options, :workspace_policy) do
      {:operation, options} ->
        options

      {nil, options} ->
        capability =
          case options[:private] do
            {:%{}, _, fields} -> Keyword.get(fields, :workspace_capability)
            _ -> nil
          end

        if Comma.Workspaces.Capabilities.known?(capability) do
          options
        else
          raise ArgumentError, "declare a Workspace authorization policy for #{path}"
        end
    end
  end
end
