defmodule SalixAgent.Profiles do
  @moduledoc """
  The Profiles' logic Comma and its stations share (systems/profiles): the
  sources, which Profiles serve a request and in what order, and how a runtime
  is given a Profile. Salix keeps the Profiles: an AccountPool record is the
  Profile as stored, with the server's own fields beside it.
  """

  alias SalixAgent.Profiles.Native

  @doc "The sources, in the order they are offered (sources.json)."
  def sources, do: Jason.decode!(Native.sources_json())

  @doc """
  The AccountPool records that serve a request, best first. `opts`: `:model`
  (the catalog model asked for), `:provider_model` (the id the provider is
  asked for it by, what a window of one model counts for) and `:now` (ms since
  the epoch). `:keep_unusable`: when none of those that serve the model can
  take it now, give them anyway.
  """
  def rank(records, opts \\ []) when is_list(records) do
    model = opts[:model]
    records = Enum.filter(records, &listed_route?(&1, model))
    profiles = Enum.map(records, &profile(&1, listed_only: listed_only?(&1, model)))

    request = %{
      "model" => blank(opts[:model]),
      "provider_model" => blank(opts[:provider_model]),
      # None that serves it is none: the request moves to another source.
      "strict" => true,
      "keep_unusable" => opts[:keep_unusable] == true,
      "now" => opts[:now] || SystemsClock.system_time(:millisecond)
    }

    case Native.rank_json(Jason.encode!(profiles), Jason.encode!(request)) do
      {:ok, ids} ->
        by_id = Map.new(records, &{&1["id"], &1})
        Enum.map(ids, &Map.fetch!(by_id, &1))

      {:error, _reason} ->
        []
    end
  end

  # A plan routes some of its maker's models only for an account that lists
  # them (`listed_only`): an account that has listed none does not serve them.
  # Baseline `routes` models stay servable (additive-only for clients not yet
  # reading per-account listings).
  defp listed_route?(%{"credential" => "subscription", "source" => source} = record, model)
       when is_binary(model) do
    case SalixAgent.Models.route(model, source) do
      {:ok, %{"listed_only" => true}} -> match?([_ | _], record["models"])
      {:ok, _} -> true
      :error -> SalixAgent.Models.get(model) != :error or model in List.wrap(record["models"])
    end
  end

  defp listed_route?(_record, _model), do: true

  defp listed_only?(%{"credential" => "subscription", "source" => source}, model)
       when is_binary(model) do
    case SalixAgent.Models.route(model, source) do
      {:ok, route} -> route["listed_only"] == true
      :error -> SalixAgent.Models.get(model) == :error
    end
  end

  defp listed_only?(_record, _model), do: false

  @doc "What a model is, however it is spelled."
  def model_key(spelled) when is_binary(spelled), do: Native.model_key_of(spelled)

  @doc """
  Whether an account has a window used up that has not refilled, of the whole
  account (a window of one model counts for that model only).
  """
  def exhausted?(record) do
    profile = record |> profile() |> Map.merge(%{"status" => "ok", "disabled" => false})

    case Native.usable_json(Jason.encode!(profile), "", SystemsClock.system_time(:millisecond)) do
      {:ok, usable} -> not usable
      {:error, _} -> false
    end
  end

  @doc """
  When an account held back by its used-up windows for a model (the id the
  provider is asked for it by) has refilled, in ms since the epoch: nil when
  no window holds it back or one that does has no known refill.
  """
  def refills_at(record, provider_model) do
    case Native.refills_at_json(
           Jason.encode!(profile(record)),
           provider_model || "",
           SystemsClock.system_time(:millisecond)
         ) do
      {:ok, at} -> at
      {:error, _} -> nil
    end
  end

  # The Profile's fields: an AccountPool record is stored as the Profile, with
  # the server's own fields beside it (sealed credentials, versions, email).
  @profile_fields ~w(id name source credential runtime endpoint protocol auth models disabled_models model env disabled status quota use_credits cooldown_until)

  @doc "An AccountPool record as the Profile the shared logic takes."
  def profile(record, opts \\ []) do
    record
    |> Map.take(@profile_fields)
    |> Map.reject(fn {_, v} -> is_nil(v) end)
    |> listed(opts[:listed_only] == true)
  end

  # A Custom Profile lists what its endpoint serves; a subscription plan's
  # discovered listing is passed only for `listed_only` routes (additive-only:
  # baseline `routes` stay servable so older clients never hit model_not_served).
  defp listed(
         %{"source" => "custom", "credential" => "api_key", "models" => [_ | _] = models} = p,
         _listed_only
       ),
       do: Map.put(p, "models", Enum.flat_map(models, &model_id/1))

  defp listed(%{"credential" => "subscription", "models" => [_ | _] = models} = p, true),
    do: Map.put(p, "models", Enum.flat_map(models, &model_id/1))

  defp listed(p, _listed_only), do: Map.delete(p, "models")

  defp model_id(id) when is_binary(id), do: [id]
  defp model_id(%{"id" => id}) when is_binary(id), do: [id]
  defp model_id(_), do: []

  @doc """
  A provider's answer about an account's allowance (what account-proxy read
  for it) as the Profile's quota.
  """
  def quota(provider, body) when is_binary(provider) do
    {:ok, json} =
      Native.quota_json(provider, Jason.encode!(body), SystemsClock.system_time(:millisecond))

    Jason.decode!(json)
  end

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value
end
