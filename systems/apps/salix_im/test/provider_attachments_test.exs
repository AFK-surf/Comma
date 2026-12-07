defmodule SalixIM.ProviderAttachmentsTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{ProviderAttachments, ProviderConversationInput}

  defmodule BillingDecisionStruct do
    defstruct [:reason]
  end

  defmodule StubWorkspace do
    def put_ref(_agent_id, _path, _ref) do
      SystemsRuntime.fetch_env!(:salix_im, :provider_attachments_test_put_ref_result)
    end
  end

  setup do
    prior =
      for {app, key} <- [
            {:salix_im, :agent_workspace_mod},
            {:salix_im, :provider_attachments_test_put_ref_result}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, StubWorkspace)

    on_exit(fn ->
      Enum.each(prior, fn {app, key, value} ->
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end)
    end)

    :ok
  end

  test "storage billing refusals report their billing reason instead of download_failed" do
    cases = [
      {{:billing_unavailable, %BillingDecisionStruct{reason: "insufficient_credits"}},
       "insufficient_credits"},
      {{:billing_unavailable, %{"reason" => "account_inactive"}}, "account_inactive"},
      {{:billing_unavailable, %{reason: "missing_account"}}, "missing_account"},
      {{:billing_unavailable, %{reason: "other_fee_error"}}, "billing_unavailable"},
      {:billing_unavailable, "billing_unavailable"}
    ]

    prepared = [
      %{
        "attachment" => %{
          "provider" => "imessage",
          "path" => "/imessage/attachments/sample-IMG_3774.PNG",
          "file_name" => "IMG_3774.PNG",
          "mime" => "image/png"
        },
        "ref" => %{"uuid" => "blob-1", "size" => 128}
      }
    ]

    for {error, expected_reason} <- cases do
      SystemsRuntime.put_env(
        :salix_im,
        :provider_attachments_test_put_ref_result,
        {:error, error}
      )

      assert {:ok, [], [failure]} = ProviderAttachments.publish("agt1_test", prepared)
      assert failure["stage_error"] == expected_reason
    end
  end

  test "provider_attachment_error message preserves insufficient_credits for the Router" do
    SystemsRuntime.put_env(
      :salix_im,
      :provider_attachments_test_put_ref_result,
      {:error, {:billing_unavailable, %BillingDecisionStruct{reason: "insufficient_credits"}}}
    )

    prepared = [
      %{
        "attachment" => %{
          "provider" => "imessage",
          "path" => "/imessage/attachments/sample-IMG_3774.PNG",
          "file_name" => "IMG_3774.PNG",
          "mime" => "image/png"
        },
        "ref" => %{"uuid" => "blob-1", "size" => 128}
      }
    ]

    assert {:ok, [], failures} = ProviderAttachments.publish("agt1_test", prepared)

    assert {:ok, message} =
             ProviderConversationInput.provider_message_attrs(
               %{
                 "content" => "",
                 "metadata" => %{
                   "provider" => "imessage",
                   "connect_id" => "imc1_test",
                   "chat_id" => "chat-1",
                   "user_id" => "sender-1"
                 }
               },
               "prt1_provider",
               "prt1_router",
               [],
               failures
             )

    assert [%{"type" => "text", "text" => "Provider attachment staging error: " <> json}] =
             message["content"]

    assert %{
             "type" => "provider_attachment_error",
             "failures" => [
               %{
                 "provider" => "imessage",
                 "path" => "/imessage/attachments/sample-IMG_3774.PNG",
                 "file_name" => "IMG_3774.PNG",
                 "reason" => "insufficient_credits"
               }
             ]
           } = Jason.decode!(json)
  end
end
