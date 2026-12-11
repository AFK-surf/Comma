defmodule SalixAgent.LLM.ModelNotFound do
  @moduledoc """
  The `llm_model_not_found` log event, which the operator alert of the same
  name reads.

  A provider that answers "model not found" for a model the product lists has
  retired it or stopped serving it on that route: every call to it fails until
  an operator changes the catalog or the route. Members cannot fix it.
  `SalixAgent.AccountPool.dispatch/4` decides which routes the product lists
  and logs each failed attempt, a fallback attempt included.
  """

  require Logger

  @doc "Whether a dispatch result is the provider saying the model is not there."
  def answered?({:error, %{} = meta}),
    do: gone?(meta["status"] || meta[:status], meta["body"] || meta[:body])

  def answered?({:error, {:http, status, body}}), do: gone?(status, body)
  def answered?({:error, {:http, status, body}, _}), do: gone?(status, body)
  def answered?(_result), do: false

  @doc """
  Logs one event. `model` is the product's model name, `provider` the route
  source that answered (a catalog source such as `openrouter` or `codex`), and
  `funding` is `platform` or `tenant`. Never raises.
  """
  def log(result, model, provider, funding) do
    Logger.warning(
      "provider answered model not found: model=#{model} provider=#{provider} funding=#{funding}",
      event: "llm_model_not_found",
      component: "salix_agent",
      model: model,
      provider: provider,
      funding: funding,
      http_status: status(result)
    )
  rescue
    _ -> :ok
  end

  defp gone?(404, _body), do: true

  defp gone?(status, body) when is_integer(status),
    do: body |> text() |> String.downcase() |> String.contains?("model_not_found")

  defp gone?(_status, _body), do: false

  defp text(body) when is_binary(body), do: body
  defp text(body), do: inspect(body)

  defp status({:error, %{} = meta}), do: meta["status"] || meta[:status]
  defp status({:error, {:http, status, _}}), do: status
  defp status({:error, {:http, status, _}, _}), do: status
end
