defmodule CommaWeb.ProactiveMailSourceTest do
  use SystemsClock.Case, async: false
  alias CommaWeb.ProactiveMailSource, as: Source

  defp message(id, body, labels \\ ~w(INBOX UNREAD)) do
    %{
      "id" => id,
      "threadId" => "t1",
      "internalDate" => "1000",
      "labelIds" => labels,
      "payload" => %{
        "mimeType" => "text/plain",
        "body" => %{"data" => Base.url_encode64(body, padding: false)},
        "headers" => [
          %{"name" => "Subject", "value" => "Approval"},
          %{"name" => "From", "value" => "client@example.test"}
        ]
      }
    }
  end

  test "keeps original body and later thread facts, not the misleading snippet" do
    first =
      message("m1", "Please approve the revised contract by Friday.") |> Map.put("snippet", "FYI")

    second =
      message("m2", "Resolved. The signature is complete.", ["SENT"])
      |> Map.put("internalDate", "2000")

    assert {:ok, result} =
             Source.normalize(
               first,
               %{"id" => "t1", "messages" => [second, first]},
               "owner@example.test"
             )

    assert result["thread_complete"]
    assert [a, b] = result["messages"]
    assert a["body"] =~ "approve the revised contract"
    assert b["body"] =~ "signature is complete"
    assert b["labels"] == ["SENT"]
    assert result["url"] =~ "authuser=owner%40example.test"
  end

  test "normalizes attachment-only Gmail messages with empty inline text parts and feeds full_mail merge" do
    attachment_only = %{
      "id" => "m-pdf",
      "threadId" => "t-pdf",
      "internalDate" => "1000",
      "labelIds" => ~w(INBOX UNREAD),
      "payload" => %{
        "mimeType" => "multipart/mixed",
        "headers" => [
          %{"name" => "Subject", "value" => "Invoice PDF"},
          %{"name" => "From", "value" => "billing@example.test"}
        ],
        "parts" => [
          %{"mimeType" => "text/plain", "body" => %{"size" => 0}},
          %{
            "mimeType" => "application/pdf",
            "filename" => "invoice.pdf",
            "body" => %{"attachmentId" => "att-1", "size" => 4096}
          }
        ]
      }
    }

    assert {:ok, normalized} =
             Source.normalize(
               attachment_only,
               %{"id" => "t-pdf", "messages" => [attachment_only]},
               "owner@example.test"
             )

    assert [%{"message_id" => "m-pdf", "body" => "", "attachments" => ["invoice.pdf"]}] =
             normalized["messages"]

    # Feed normalized Gmail output + read attachments directly through ProactiveCheck.merge_full_mail/2.
    mail_with_attachments =
      Map.merge(normalized, %{
        "attachments_read" => true,
        "attachments" => [%{"name" => "invoice.pdf", "text" => "Total due $120"}]
      })

    item = %{
      "toolkit" => "gmail",
      "messageId" => "m-pdf",
      "context" => %{"scope" => "snippet", "text" => "", "attachments" => "unread"}
    }

    assert {:ok, merged} = CommaWeb.ProactiveCheck.merge_full_mail(item, mail_with_attachments)
    assert merged["context"]["attachments"] == "read"
    assert merged["context"]["text"] =~ "invoice.pdf"
    assert merged["context"]["text"] =~ "Total due $120"

    # Empty message with NO attachments still fails normalization.
    empty_no_att = %{
      "id" => "m-empty",
      "threadId" => "t-empty",
      "internalDate" => "1000",
      "labelIds" => ~w(INBOX),
      "payload" => %{
        "mimeType" => "text/plain",
        "headers" => [%{"name" => "Subject", "value" => "Empty"}],
        "body" => %{"size" => 0}
      }
    }

    assert {:error, :mail_body_unavailable_or_too_large} =
             Source.normalize(
               empty_no_att,
               %{"id" => "t-empty", "messages" => [empty_no_att]},
               "owner@example.test"
             )

    # Empty text/plain placeholder falls back to non-empty text/html instead of dropping the body.
    empty_plain_with_html = %{
      "id" => "m-html-fallback",
      "threadId" => "t-html-fallback",
      "internalDate" => "1000",
      "labelIds" => ~w(INBOX UNREAD),
      "payload" => %{
        "mimeType" => "multipart/alternative",
        "headers" => [
          %{"name" => "Subject", "value" => "HTML Only Receipt"},
          %{"name" => "From", "value" => "billing@example.test"}
        ],
        "parts" => [
          %{"mimeType" => "text/plain", "body" => %{"size" => 0}},
          %{
            "mimeType" => "text/html",
            "body" => %{
              "data" => Base.url_encode64("<p>Receipt total: $99</p>", padding: false)
            }
          }
        ]
      }
    }

    assert {:ok, html_normalized} =
             Source.normalize(
               empty_plain_with_html,
               %{"id" => "t-html-fallback", "messages" => [empty_plain_with_html]},
               "owner@example.test"
             )

    assert [%{"body" => "Receipt total: $99"}] = html_normalized["messages"]

    # HTML-only text/plain placeholder falls back to text/html across normalize/3, text/1, and quote_body/1.
    html_stub_with_code = %{
      "id" => "m-html-stub",
      "threadId" => "t-html-stub",
      "internalDate" => "1000",
      "labelIds" => ~w(INBOX UNREAD),
      "payload" => %{
        "mimeType" => "multipart/alternative",
        "headers" => [
          %{"name" => "Subject", "value" => "Your PopVPN Verification Code"},
          %{"name" => "From", "value" => "PopVPN <noreply@popvpn.app>"}
        ],
        "parts" => [
          %{
            "mimeType" => "text/plain",
            "body" => %{
              "data" =>
                Base.url_encode64(
                  "This message requires an HTML-capable email client.",
                  padding: false
                )
            }
          },
          %{
            "mimeType" => "text/html",
            "body" => %{
              "data" =>
                Base.url_encode64(
                  "<html><body><p>Your verification code is <b>482913</b>. Valid for 10 minutes.</p></body></html>",
                  padding: false
                )
            }
          }
        ]
      }
    }

    assert {:ok, stub_text} = Source.text(html_stub_with_code)
    assert stub_text =~ "482913"
    assert {:mail_html, quoted_html} = Source.quote_body(html_stub_with_code)
    assert quoted_html =~ "482913"

    assert {:ok, stub_normalized} =
             Source.normalize(
               html_stub_with_code,
               %{"id" => "t-html-stub", "messages" => [html_stub_with_code]},
               "owner@example.test"
             )

    assert [%{"body" => stub_body}] = stub_normalized["messages"]
    assert stub_body =~ "482913"
    refute stub_body =~ "HTML-capable email client"

    # Substantive text/plain still takes precedence over text/html.
    substantive_plain =
      put_in(
        html_stub_with_code,
        ["payload", "parts", Access.at(0), "body", "data"],
        Base.url_encode64("Plain text contract approval needed by 5 PM.", padding: false)
      )

    assert {:ok, "Plain text contract approval needed by 5 PM."} = Source.text(substantive_plain)

    # Multipart/mixed with one real text/plain part + one HTML placeholder part preserves real text/plain.
    mixed_real_and_stub = %{
      "id" => "m-mixed-keep",
      "threadId" => "t-mixed-keep",
      "internalDate" => "1000",
      "labelIds" => ~w(INBOX UNREAD),
      "payload" => %{
        "mimeType" => "multipart/mixed",
        "headers" => [
          %{"name" => "Subject", "value" => "Invoice approval"},
          %{"name" => "From", "value" => "boss@example.test"}
        ],
        "parts" => [
          %{
            "mimeType" => "text/plain",
            "body" => %{"data" => Base.url_encode64("Thanks, approved.", padding: false)}
          },
          %{
            "mimeType" => "multipart/alternative",
            "parts" => [
              %{
                "mimeType" => "text/plain",
                "body" => %{
                  "data" =>
                    Base.url_encode64(
                      "This message requires an HTML-capable email client.",
                      padding: false
                    )
                }
              },
              %{
                "mimeType" => "text/html",
                "body" => %{
                  "data" => Base.url_encode64("<p>Invoice attached</p>", padding: false)
                }
              }
            ]
          }
        ]
      }
    }

    assert {:ok, mixed_text} = Source.text(mixed_real_and_stub)
    assert mixed_text =~ "Thanks, approved."

    # Single text/plain mentioning "requires an HTML" inside real prose is NOT misclassified as a stub.
    prose_mentioning_html =
      put_in(
        html_stub_with_code,
        ["payload", "parts", Access.at(0), "body", "data"],
        Base.url_encode64("Export requires an HTML parser. Approved.", padding: false)
      )

    assert {:ok, "Export requires an HTML parser. Approved."} = Source.text(prose_mentioning_html)

    # Empty/unreadable HTML does NOT drop the text/plain stub.
    empty_html_stub =
      put_in(
        html_stub_with_code,
        ["payload", "parts", Access.at(1), "body", "data"],
        Base.url_encode64("<style>body{color:red}</style>", padding: false)
      )

    assert {:ok, "This message requires an HTML-capable email client."} =
             Source.text(empty_html_stub)
  end

  test "truncates oversized UTF-8 Gmail bodies and threads instead of failing closed, preserving attachments" do
    # 1. Single message > 8 KB with multi-byte UTF-8 characters truncates safely and sets truncated flags.
    long_body = "Invoice summary: " <> String.duplicate("中文协议条款", 600)
    assert byte_size(long_body) > 8_000
    long_msg = message("m-long", long_body)

    assert {:ok, long_res} =
             Source.normalize(
               long_msg,
               %{"id" => "t1", "messages" => [long_msg]},
               "owner@example.test"
             )

    assert long_res["thread_complete"] == false
    assert [normalized_long] = long_res["messages"]
    assert normalized_long["truncated"] == true
    assert String.valid?(normalized_long["body"])
    assert byte_size(normalized_long["body"]) <= 8_000
    assert String.starts_with?(normalized_long["body"], "Invoice summary: ")
    assert byte_size(Jason.encode!(long_res["messages"])) <= 12_000

    # Feed truncated message + attachment through ProactiveCheck.merge_full_mail/2.
    item = %{
      "toolkit" => "gmail",
      "messageId" => "m-long",
      "context" => %{"scope" => "snippet", "text" => "Invoice", "attachments" => "unread"}
    }

    mail_with_att =
      Map.merge(long_res, %{
        "attachments_read" => true,
        "attachments" => [%{"name" => "terms.txt", "text" => "Signed addendum"}]
      })

    assert {:ok, merged} = CommaWeb.ProactiveCheck.merge_full_mail(item, mail_with_att)
    assert merged["context"]["truncated"] == true
    assert merged["context"]["attachments"] == "read"
    assert merged["context"]["text"] =~ "Invoice summary:"
    assert merged["context"]["text"] =~ "Signed addendum"

    # 2. Multi-message thread > 12 KB keeps target and trimmed newest resolving reply chronologically.
    older = message("m-old", String.duplicate("A", 5_000)) |> Map.put("internalDate", "1000")

    target =
      message("m-target", "Target request: " <> String.duplicate("B", 5_800))
      |> Map.put("internalDate", "2000")

    newest =
      message(
        "m-new",
        "Resolved. The signature is complete.\n" <> String.duplicate("C", 6_200),
        ["SENT"]
      )
      |> Map.put("internalDate", "3000")

    assert {:ok, thread_res} =
             Source.normalize(
               target,
               %{"id" => "t1", "messages" => [newest, older, target]},
               "owner@example.test"
             )

    assert thread_res["thread_complete"] == false
    assert byte_size(Jason.encode!(thread_res["messages"])) <= 12_000
    ids = Enum.map(thread_res["messages"], & &1["message_id"])
    assert "m-target" in ids
    assert "m-new" in ids
    assert Enum.sort_by(thread_res["messages"], & &1["sent_at_ms"]) == thread_res["messages"]
    new_kept = Enum.find(thread_res["messages"], &(&1["message_id"] == "m-new"))
    assert new_kept["body"] =~ "Resolved. The signature is complete."
    assert new_kept["truncated"] == true

    # 3. Gmail thread > 20 messages keeps target + newest 19 and sets thread_complete false.
    many =
      for i <- 1..25 do
        message("m-#{i}", "Message #{i}") |> Map.put("internalDate", Integer.to_string(i * 1000))
      end

    target_early = Enum.at(many, 2)

    assert {:ok, many_res} =
             Source.normalize(
               target_early,
               %{"id" => "t1", "messages" => many},
               "owner@example.test"
             )

    assert many_res["thread_complete"] == false
    assert length(many_res["messages"]) == 20
    many_ids = Enum.map(many_res["messages"], & &1["message_id"])
    assert "m-3" in many_ids
    assert "m-25" in many_ids
    refute "m-1" in many_ids

    # 4. JSON-escaped quotes inflating encoded size past 12 KB still fit within 12 KB JSON.
    quoted_msg = message("m-quotes", String.duplicate(~s("), 7_500))

    assert {:ok, quoted_res} =
             Source.normalize(
               quoted_msg,
               %{"id" => "t1", "messages" => [quoted_msg]},
               "owner@example.test"
             )

    assert quoted_res["thread_complete"] == false
    assert byte_size(Jason.encode!(quoted_res["messages"])) <= 12_000
    assert [%{"truncated" => true, "body" => body}] = quoted_res["messages"]
    assert body != ""
  end

  defmodule LongAttachmentProxy do
    def create_proxy_session(_settings, _group, _account, "gmail", _opts), do: {:ok, "s-long"}
    def delete_proxy_session(_settings, "s-long"), do: :ok

    def proxy_execute(_settings, "s-long", %{"endpoint" => endpoint}, _opts) do
      long_text = "Long incident report: " <> String.duplicate("详情内容", 1_000)

      msg = %{
        "id" => "m-long-att",
        "threadId" => "t-long-att",
        "internalDate" => "1000",
        "labelIds" => ~w(INBOX UNREAD),
        "payload" => %{
          "mimeType" => "multipart/mixed",
          "headers" => [
            %{"name" => "Subject", "value" => "Crash Dump"},
            %{"name" => "From", "value" => "user@example.test"}
          ],
          "parts" => [
            %{
              "mimeType" => "text/plain",
              "body" => %{"data" => Base.url_encode64(long_text, padding: false)}
            },
            %{
              "mimeType" => "text/plain",
              "filename" => "crash.log",
              "body" => %{"attachmentId" => "att-long-1", "size" => 24}
            }
          ]
        }
      }

      data =
        cond do
          String.ends_with?(endpoint, "/profile") ->
            %{"emailAddress" => "owner@example.test"}

          String.contains?(endpoint, "/attachments/att-long-1") ->
            %{"data" => Base.url_encode64("panic: nil pointer deref", padding: false)}

          String.contains?(endpoint, "/messages/m-long-att") ->
            msg

          String.contains?(endpoint, "/threads/t-long-att") ->
            %{"id" => "t-long-att", "messages" => [msg]}
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  test "read/4 still reads attachments when Gmail message body exceeds 8 KB" do
    previous = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, LongAttachmentProxy)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_web, :composio_client_mod, previous),
        else: SystemsRuntime.delete_env(:salix_web, :composio_client_mod)
    end)

    assert {:ok, mail} = Source.read(%{}, "owner-group", "gmail-acc", "m-long-att")
    assert mail["thread_complete"] == false
    assert mail["attachments_read"] == true
    assert [%{"truncated" => true, "body" => body}] = mail["messages"]
    assert byte_size(body) <= 8_000
    assert String.valid?(body)

    assert [%{"name" => "crash.log", "text" => "panic: nil pointer deref", "truncated" => false}] =
             mail["attachments"]
  end

  test "normalize derives Gmail URL fragment from labels and guards non-map MIME bodies" do
    for {labels, expected_fragment} <- [
          {~w(INBOX UNREAD), "#inbox/m1"},
          {~w(SPAM UNREAD), "#spam/m1"},
          {~w(INBOX SPAM), "#spam/m1"},
          {~w(SENT), "#sent/m1"},
          {~w(UNREAD Label_Support), "#all/m1"}
        ] do
      msg = message("m1", "Hello", labels)

      assert {:ok, res} =
               Source.normalize(msg, %{"id" => "t1", "messages" => [msg]}, "owner@example.test")

      assert res["url"] ==
               "https://mail.google.com/mail/?authuser=owner%40example.test" <> expected_fragment
    end

    bad_body_msg = %{
      "id" => "m-bad",
      "threadId" => "t1",
      "internalDate" => "1000",
      "labelIds" => ~w(UNREAD),
      "payload" => %{"mimeType" => "text/plain", "headers" => [], "body" => "bad"}
    }

    assert {:error, :invalid_mail_mime} = Source.text(bad_body_msg)
    assert Source.quote_body(bad_body_msg) == nil

    assert {:error, :invalid_mail_mime} =
             Source.normalize(
               bad_body_msg,
               %{"id" => "t1", "messages" => [bad_body_msg]},
               "owner@example.test"
             )
  end
end
