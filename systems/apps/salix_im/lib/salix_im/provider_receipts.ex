defmodule SalixIM.ProviderReceipts do
  @moduledoc false

  alias SalixStore.{CasRecord, Keys, S3}

  def record_slack(connect_id, event_id),
    do: record(Keys.ctl_im_slack_event_receipt(connect_id, event_id), connect_id, event_id)

  def fetch_slack(connect_id, event_id),
    do: CasRecord.get(Keys.ctl_im_slack_event_receipt(connect_id, event_id))

  def delete_slack(connect_id, event_id),
    do: delete(Keys.ctl_im_slack_event_receipt(connect_id, event_id))

  def wechat_completed?(connect_id, event_id) do
    case CasRecord.get(Keys.ctl_im_wechat_event_receipt(connect_id, event_id)) do
      {:ok, %{"completed_at" => _}} -> {:ok, true}
      {:ok, _legacy_receipt} -> {:ok, false}
      {:error, :not_found} -> {:ok, false}
      error -> error
    end
  end

  def complete_wechat(connect_id, event_id) do
    CasRecord.update(Keys.ctl_im_wechat_event_receipt(connect_id, event_id), fn current ->
      (current || %{"connect_id" => connect_id, "event_id" => event_id, "created_at" => now()})
      |> Map.put_new("completed_at", now())
    end)
  end

  def record_telegram(connect_id, event_id),
    do: record(Keys.ctl_im_telegram_event_receipt(connect_id, event_id), connect_id, event_id)

  def delete_telegram(connect_id, event_id),
    do: delete(Keys.ctl_im_telegram_event_receipt(connect_id, event_id))

  def record_feishu(connect_id, message_id),
    do: record(Keys.ctl_im_feishu_event_receipt(connect_id, message_id), connect_id, message_id)

  def delete_feishu(connect_id, message_id),
    do: delete(Keys.ctl_im_feishu_event_receipt(connect_id, message_id))

  def record_lark(connect_id, message_id),
    do: record(Keys.ctl_im_lark_event_receipt(connect_id, message_id), connect_id, message_id)

  @doc "True when a Lark message already has its receipt."
  def lark_recorded?(connect_id, message_id) do
    case CasRecord.get(Keys.ctl_im_lark_event_receipt(connect_id, message_id)) do
      {:ok, _receipt} -> true
      _missing -> false
    end
  end

  def delete_lark(connect_id, message_id),
    do: delete(Keys.ctl_im_lark_event_receipt(connect_id, message_id))

  defp record(key, connect_id, event_id) do
    event_id = trim(event_id)

    if event_id == "" do
      {:ok, true}
    else
      rec = %{"connect_id" => connect_id, "event_id" => event_id, "created_at" => now()}

      case CasRecord.create(key, rec) do
        {:ok, _record} -> {:ok, true}
        {:error, :exists} -> {:ok, false}
        {:error, _} = error -> error
      end
    end
  end

  defp delete(key), do: S3.delete(key)

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
  defp now, do: SystemsClock.system_time(:millisecond)
end
