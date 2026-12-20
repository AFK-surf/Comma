defmodule SalixVerifiedKernel.Session.ProviderReplies do
  @moduledoc false

  @routes [
    %{
      provider: "slack",
      operations: ["reply_message"],
      params: [
        %{name: "channel", context_key: "channel_id", fallback_key: nil, optional_on_send: false},
        %{
          name: "thread_ts",
          context_key: "thread_ts",
          fallback_key: "message_ts",
          optional_on_send: false
        }
      ],
      exclude_onboarding: true
    },
    %{
      provider: "feishu",
      operations: ["reply_text", "reply_file"],
      params: [
        %{
          name: "message_id",
          context_key: "message_id",
          fallback_key: nil,
          optional_on_send: false
        }
      ],
      exclude_onboarding: false
    },
    %{
      provider: "lark",
      operations: ["send_message"],
      params: [
        %{name: "chat_id", context_key: "chat_id", fallback_key: nil, optional_on_send: false},
        %{name: "reply_to", context_key: "message_id", fallback_key: nil, optional_on_send: false}
      ],
      exclude_onboarding: false
    },
    %{
      provider: "imessage",
      operations: ["send_message", "send_image", "send_file"],
      params: [
        %{name: "chat_id", context_key: "chat_id", fallback_key: nil, optional_on_send: false}
      ],
      exclude_onboarding: false
    },
    %{
      provider: "wechat",
      operations: ["reply_text", "reply_image", "reply_file", "reply_video"],
      params: [],
      exclude_onboarding: false
    },
    %{
      provider: "signal",
      operations: ["send_message"],
      params: [
        %{name: "chat_id", context_key: "chat_id", fallback_key: nil, optional_on_send: true}
      ],
      exclude_onboarding: false
    },
    %{
      provider: "qq",
      operations: ["send_message"],
      params: [
        %{name: "chat_id", context_key: "chat_id", fallback_key: nil, optional_on_send: true}
      ],
      exclude_onboarding: false
    },
    %{
      provider: "line",
      operations: ["send_message"],
      params: [
        %{name: "chat_id", context_key: "chat_id", fallback_key: nil, optional_on_send: true}
      ],
      exclude_onboarding: false
    },
    %{
      provider: "wecom",
      operations: ["send_message"],
      params: [
        %{name: "chat_id", context_key: "chat_id", fallback_key: nil, optional_on_send: true}
      ],
      exclude_onboarding: false
    }
  ]

  @spec route_for(term()) :: map() | nil
  def route_for(provider) when is_binary(provider) do
    Enum.find(@routes, &(&1.provider === provider))
  end

  def route_for(_provider), do: nil

  @spec optional_params_for_tool(term()) :: [binary()]
  def optional_params_for_tool(tool) when is_binary(tool) do
    if String.valid?(tool) do
      case String.split(tool, ".") do
        ["im_api", provider, op] ->
          case Enum.find(@routes, fn route ->
                 route.provider === provider and op in route.operations
               end) do
            nil -> []
            route -> route.params |> Enum.filter(& &1.optional_on_send) |> Enum.map(& &1.name)
          end

        _ ->
          []
      end
    else
      []
    end
  end

  def optional_params_for_tool(_tool), do: []

  @spec failure_provider?(term()) :: boolean()
  def failure_provider?(provider) do
    provider === "telegram" or provider === "internal" or route_for(provider) !== nil
  end
end
