defmodule SalixIM.Provider.LarkSuite.Region do
  @moduledoc """
  Fixed Feishu and Lark bindings for the shared OpenAPI implementation.

  The provider entry points select these bindings. A connect or tool argument
  cannot select another region's HTTP host, credentials, or message storage.
  """

  alias SalixIM.Provider.{Feishu, Lark}
  alias SalixIM.{FeishuFiles, FeishuMessageMirror, LarkFiles, LarkMessageRecord}
  alias SalixIM.Ports.{FeishuUserAccounts, LarkUserAccounts}

  alias SalixStore.{
    FeishuMirrorBackfillLedger,
    FeishuMirrorOutbox,
    LarkMirrorBackfillLedger,
    LarkMirrorOutbox
  }

  def feishu do
    %{
      provider: "feishu",
      product: "Feishu",
      provider_module: Feishu,
      api: Feishu.API,
      api_base: "https://open.feishu.cn/open-apis",
      api_base_env: :feishu_api_base_url,
      app_availability: Feishu.AppAvailability,
      token_cache_table: :salix_im_feishu_tenant_token_cache,
      member_cache_table: :salix_im_feishu_app_member_cache,
      resource_ref_key_domain: "salix-im/feishu/resource-ref/v2/signing-key",
      resource_mac_domain: "salix-im/feishu/resource-ref/v2",
      resource_prefix: "fr2.",
      activation_mac_domain: "salix-im/feishu/meeting-activation/v1",
      activation_prefix: "fma1.",
      directory: Feishu.Directory,
      directory_snapshot: Feishu.DirectorySnapshot,
      directory_key: :ctl_im_feishu_directory,
      docx_url: "https://www.feishu.cn/docx/",
      document_domain: "feishu.cn",
      opposite_document_domain: "larksuite.com",
      foreign_document_error:
        "Lark international documents are not supported by this Feishu connection; use a feishu.cn document",
      applink: "https://applink.feishu.cn",
      user_accounts: FeishuUserAccounts,
      minutes: Feishu.Minutes,
      renderer: Feishu.MessageRenderer,
      files: FeishuFiles,
      file_max_env: :feishu_file_max_bytes,
      download_bytes_key: :feishu_download_bytes,
      error_body_key: :feishu_error_body,
      task_card_kind: "feishu_task_card",
      invalid_task_card: :invalid_feishu_task_card_projection,
      replay_card: :replay_feishu_task_card_write,
      message_store: FeishuMessageMirror,
      mirror_event: :feishu_mirror,
      mirror_reader_env: :feishu_mirror_reader_mod,
      invalid_read: :invalid_feishu_mirror_read,
      invalid_scope: :invalid_feishu_mirror_scope,
      ledger: FeishuMirrorBackfillLedger,
      outbox: FeishuMirrorOutbox,
      drainer_env: :feishu_message_mirror_outbox_drainer,
      drainer_tasks: FeishuMessageMirror.OutboxDrainer.Tasks,
      backfill: FeishuMessageMirror.Backfill,
      backfill_env: :feishu_message_mirror_backfill,
      backfill_tasks: FeishuMessageMirror.BackfillRunner.Tasks,
      list_backfill_connects: :list_feishu_mirror_backfill_connects,
      backfill_log: "feishu mirror backfill"
    }
  end

  def lark do
    %{
      provider: "lark",
      product: "Lark",
      provider_module: Lark,
      api: Lark.API,
      api_base: "https://open.larksuite.com/open-apis",
      api_base_env: :lark_api_base_url,
      app_availability: Lark.AppAvailability,
      token_cache_table: :salix_im_lark_tenant_token_cache,
      member_cache_table: :salix_im_lark_app_member_cache,
      resource_ref_key_domain: "salix-im/lark/resource-ref/v1/signing-key",
      resource_mac_domain: "salix-im/lark/resource-ref/v1",
      resource_prefix: "lr1.",
      activation_mac_domain: "salix-im/lark/meeting-activation/v1",
      activation_prefix: "lma1.",
      directory: Lark.Directory,
      directory_snapshot: Lark.DirectorySnapshot,
      directory_key: :ctl_im_lark_directory,
      docx_url: "https://www.larksuite.com/docx/",
      document_domain: "larksuite.com",
      opposite_document_domain: "feishu.cn",
      foreign_document_error:
        "Feishu documents are not supported by this Lark connection; use the Feishu connect for a feishu.cn document",
      applink: "https://applink.larksuite.com",
      user_accounts: LarkUserAccounts,
      minutes: Lark.Minutes,
      renderer: Lark.MessageRenderer,
      files: LarkFiles,
      file_max_env: :lark_file_max_bytes,
      download_bytes_key: :lark_download_bytes,
      error_body_key: :lark_error_body,
      task_card_kind: "lark_task_card",
      invalid_task_card: :invalid_lark_task_card_projection,
      replay_card: :replay_lark_task_card_write,
      message_store: LarkMessageRecord,
      mirror_event: :lark_mirror,
      mirror_reader_env: :lark_mirror_reader_mod,
      invalid_read: :invalid_lark_mirror_read,
      invalid_scope: :invalid_lark_mirror_scope,
      ledger: LarkMirrorBackfillLedger,
      outbox: LarkMirrorOutbox,
      drainer_env: :lark_message_record_outbox_drainer,
      drainer_tasks: LarkMessageRecord.OutboxDrainer.Tasks,
      backfill: LarkMessageRecord.Backfill,
      backfill_env: :lark_message_record_backfill,
      backfill_tasks: LarkMessageRecord.BackfillRunner.Tasks,
      list_backfill_connects: :list_lark_message_record_backfill_connects,
      backfill_log: "lark record backfill"
    }
  end

  @doc false
  def operation(api, %{provider: provider}) do
    prefix = provider <> "."

    size = byte_size(prefix)

    case api do
      <<^prefix::binary-size(^size), operation::binary>> -> {:ok, operation}
      _ -> :error
    end
  end
end
