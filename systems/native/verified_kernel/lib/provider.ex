defmodule SalixVerifiedKernel.Provider do
  @moduledoc false

  alias SalixVerifiedKernel.Provider.Dispatch

  def call(operation, payload) do
    Dispatch.run(operation, payload)
  rescue
    e in ArgumentError ->
      reraise ArgumentError,
              "invalid provider input: #{inspect(Exception.message(e))}",
              __STACKTRACE__
  end

  def body(protocol, _cfg, {:encoded_provider_request, protocol, body}, _tools, _mode)
      when is_binary(body),
      do: body

  def body(protocol, cfg, messages, tools, mode) when is_list(messages) do
    call(:encoded_body, {protocol, Map.delete(cfg, :transport), messages, tools, mode})
  end

  def endpoint(protocol, cfg, mode),
    do: call(:endpoint, {protocol, Map.delete(cfg, :transport), mode})

  def site_anthropic(cfg, messages, system, temperature, top_p, mode),
    do:
      call(
        :site_anthropic,
        {Map.delete(cfg, :transport), messages, system, temperature, top_p, mode}
      )

  def stream(resident, operation, payload) do
    Dispatch.resident(resident, operation, payload)
  end
end
