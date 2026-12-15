defmodule CommaWeb.ProactiveOutlookMailSourceTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  alias CommaWeb.{ProactiveOutlookMailSource, ProactiveRoutine}

  defp message(id, body \\ "<p>Please review</p>") do
    %{
      "id" => id,
      "conversationId" => "thread-1",
      "webLink" => "https://outlook.office.com/mail/id/" <> id,
      "subject" => "Review",
      "from" => %{"emailAddress" => %{"address" => "sender@example.com"}},
      "body" => %{"contentType" => "html", "content" => body},
      "sentDateTime" => "2026-10-02T12:00:00Z",
      "hasAttachments" => false
    }
  end

  defmodule Proxy do
    def create_proxy_session(_settings, group, account, toolkit, _opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:session, group, account, toolkit})
      {:ok, "test-session"}
    end

    def delete_proxy_session(_settings, "test-session"),
      do: SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), :deleted_session)

    def proxy_execute(
          _settings,
          "test-session",
          %{"method" => "GET", "endpoint" => endpoint} = request,
          _opts
        ) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:endpoint, endpoint, request["parameters"]}
      )

      message = %{
        "id" => "AAMk1=",
        "conversationId" => "thread-1",
        "webLink" => "https://outlook.office.com/mail/id/AAMk1",
        "subject" => "Review",
        "body" => %{"contentType" => "text", "content" => "Please review"},
        "sentDateTime" => "2026-10-02T12:00:00Z"
      }

      data =
        cond do
          String.contains?(endpoint, "/messages/AAMk1%3D") -> message
          String.contains?(endpoint, "/messages?") -> %{"value" => [message]}
          true -> %{"id" => "self", "mail" => "me@example.com"}
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  test "pins proxy to Outlook account and checks full conversation before returning" do
    previous = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, Proxy)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_web, :composio_client_mod, previous),
        else: SystemsRuntime.delete_env(:salix_web, :composio_client_mod)
    end)

    assert {:ok, %{"mailbox" => "me@example.com", "thread_complete" => true}} =
             ProactiveOutlookMailSource.read(%{}, "owner-group", "outlook-account", "AAMk1=")

    assert_received {:session, "owner-group", "outlook-account", "outlook"}
    # Graph returns text bodies only when asked; its default is HTML.
    text = [
      %{"name" => "Prefer", "value" => ~s(outlook.body-content-type="text"), "type" => "header"}
    ]

    assert_received {:endpoint, "https://graph.microsoft.com/v1.0/me/messages/AAMk1%3D" <> _,
                     ^text}

    assert_received {:endpoint, "https://graph.microsoft.com/v1.0/me/messages?" <> query, ^text}
    assert URI.decode(query) =~ "uniqueBody"
    assert_received :deleted_session

    assert {:error, :invalid_message_id} =
             ProactiveOutlookMailSource.read(%{}, "owner-group", "outlook-account", "../other")
  end

  defmodule AttachmentProxy do
    def create_proxy_session(_settings, _group, _account, "outlook", _opts),
      do: {:ok, "test-session"}

    def delete_proxy_session(_settings, "test-session"), do: :ok

    def proxy_execute(_settings, "test-session", %{"endpoint" => endpoint}, _opts) do
      message = %{
        "id" => "AAMk1=",
        "conversationId" => "thread-1",
        "webLink" => "https://outlook.office.com/mail/id/AAMk1",
        "subject" => "Error report",
        "body" => %{"contentType" => "text", "content" => "Details in the file."},
        "sentDateTime" => "2026-10-02T12:00:00Z",
        "hasAttachments" => true
      }

      file = fn id, name, type, size ->
        %{
          "@odata.type" => "#microsoft.graph.fileAttachment",
          "id" => id,
          "name" => name,
          "contentType" => type,
          "size" => size,
          "isInline" => false
        }
      end

      data =
        case URI.parse(endpoint).path do
          "/v1.0/me" ->
            %{"id" => "self", "mail" => "me@example.com"}

          "/v1.0/me/messages" ->
            %{"value" => [message]}

          "/v1.0/me/messages/AAMk1%3D" ->
            message

          "/v1.0/me/messages/AAMk1%3D/attachments" ->
            %{
              "value" => [
                file.("log", "crash.log", "application/octet-stream", 40),
                file.("pdf", "invoice.pdf", "application/pdf", 9_000),
                file.("big", "dump.txt", "text/plain", 5_000_000)
              ]
            }

          "/v1.0/me/messages/AAMk1%3D/attachments/log" ->
            %{"contentBytes" => Base.encode64("ScreenCam 1.0.15 crashed")}
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  test "reads the message's small text attachments and names the others" do
    previous = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, AttachmentProxy)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_web, :composio_client_mod, previous),
        else: SystemsRuntime.delete_env(:salix_web, :composio_client_mod)
    end)

    assert {:ok, %{"attachments_read" => true, "attachments" => files}} =
             ProactiveOutlookMailSource.read(%{}, "owner-group", "outlook-account", "AAMk1=")

    assert [
             %{"name" => "crash.log", "text" => "ScreenCam 1.0.15 crashed", "truncated" => false},
             %{"name" => "invoice.pdf"} = pdf,
             %{"name" => "dump.txt"} = big
           ] = files

    refute Map.has_key?(pdf, "text")
    refute Map.has_key?(big, "text")
  end

  test "normalizes attachment-only Outlook messages with empty body and feeds full_mail merge" do
    empty_with_attachment =
      message("AAMk-att", "")
      |> Map.put("body", %{"contentType" => "text", "content" => "   "})
      |> Map.put("hasAttachments", true)

    assert {:ok, normalized} =
             ProactiveOutlookMailSource.normalize(
               empty_with_attachment,
               %{"value" => [empty_with_attachment]},
               "me@example.com"
             )

    assert [%{"message_id" => "AAMk-att", "body" => "", "attachments" => ["unread attachments"]}] =
             normalized["messages"]

    item = %{
      "toolkit" => "outlook",
      "messageId" => "AAMk-att",
      "context" => %{"scope" => "snippet", "text" => "", "attachments" => "unread"}
    }

    mail_with_attachments =
      Map.merge(normalized, %{
        "attachments_read" => true,
        "attachments" => [%{"name" => "notes.txt", "text" => "Signed contract attached"}]
      })

    assert {:ok, merged} = CommaWeb.ProactiveCheck.merge_full_mail(item, mail_with_attachments)
    assert merged["context"]["attachments"] == "read"
    assert merged["context"]["text"] =~ "Signed contract attached"

    # Empty Outlook message without attachments still fails normalization.
    empty_without_attachment =
      message("AAMk-empty", "")
      |> Map.put("body", %{"contentType" => "text", "content" => ""})
      |> Map.put("hasAttachments", false)

    assert {:error, :mail_body_unavailable_or_too_large} =
             ProactiveOutlookMailSource.normalize(
               empty_without_attachment,
               %{"value" => [empty_without_attachment]},
               "me@example.com"
             )
  end

  test "truncates oversized Outlook bodies and single-page threads while failing closed on paginated threads" do
    # 1. Single Outlook message > 8 KB UTF-8 truncates cleanly instead of failing.
    long_body = "Contract summary: " <> String.duplicate("中文条款详情", 600)
    assert byte_size(long_body) > 8_000

    long_msg =
      message("AAMk-long", "")
      |> Map.put("body", %{"contentType" => "text", "content" => long_body})

    assert {:ok, long_res} =
             ProactiveOutlookMailSource.normalize(
               long_msg,
               %{"value" => [long_msg]},
               "me@example.com"
             )

    assert long_res["thread_complete"] == false
    assert [kept] = long_res["messages"]
    assert kept["truncated"] == true
    assert String.valid?(kept["body"])
    assert byte_size(kept["body"]) <= 8_000
    assert String.starts_with?(kept["body"], "Contract summary: ")

    # 2. Single-page Outlook thread > 12 KB fits within 12 KB keeping target and newest reply.
    older =
      message("AAMk-old", "")
      |> Map.put("body", %{"contentType" => "text", "content" => String.duplicate("A", 5_000)})
      |> Map.put("sentDateTime", "2026-10-02T10:00:00Z")

    target =
      message("AAMk-target", "")
      |> Map.put(
        "body",
        %{"contentType" => "text", "content" => "Need sign-off: " <> String.duplicate("B", 5_800)}
      )
      |> Map.put("sentDateTime", "2026-10-02T11:00:00Z")

    newest =
      message("AAMk-new", "")
      |> Map.put(
        "body",
        %{
          "contentType" => "text",
          "content" => "Approved and signed.\n" <> String.duplicate("C", 6_200)
        }
      )
      |> Map.put("sentDateTime", "2026-10-02T12:00:00Z")

    assert {:ok, thread_res} =
             ProactiveOutlookMailSource.normalize(
               target,
               %{"value" => [older, target, newest]},
               "me@example.com"
             )

    assert thread_res["thread_complete"] == false
    assert byte_size(Jason.encode!(thread_res["messages"])) <= 12_000
    ids = Enum.map(thread_res["messages"], & &1["message_id"])
    assert "AAMk-target" in ids
    assert "AAMk-new" in ids
    newest_kept = Enum.find(thread_res["messages"], &(&1["message_id"] == "AAMk-new"))
    assert newest_kept["body"] =~ "Approved and signed."
    assert newest_kept["truncated"] == true

    # 3. Paginated Outlook thread (@odata.nextLink) still fails closed.
    assert {:error, :mail_thread_incomplete_or_too_large} =
             ProactiveOutlookMailSource.normalize(
               target,
               %{"value" => [target], "@odata.nextLink" => "https://graph.microsoft.com/next"},
               "me@example.com"
             )
  end

  test "accepts outlook.cloud.microsoft webLinks consistently with the Outlook member source" do
    cloud_msg =
      message("AAMk-cloud", "Status update")
      |> Map.put("webLink", "https://outlook.cloud.microsoft/mail/id/AAMk-cloud")

    assert {:ok, normalized} =
             ProactiveOutlookMailSource.normalize(
               cloud_msg,
               %{"value" => [cloud_msg]},
               "me@example.com"
             )

    assert normalized["url"] == "https://outlook.cloud.microsoft/mail/id/AAMk-cloud"
  end
end
