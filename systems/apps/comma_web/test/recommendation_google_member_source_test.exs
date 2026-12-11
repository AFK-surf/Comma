defmodule CommaWeb.RecommendationGoogleMemberSourceTest do
  use SystemsClock.Case, async: true
  alias CommaWeb.RecommendationGoogleMemberSource, as: Source

  @gmail "https://gmail.googleapis.com/gmail/v1/users/me"
  @calendar "https://www.googleapis.com/calendar/v3/calendars/primary"
  @drive "https://www.googleapis.com/drive/v3"

  # Answers official API requests by URL path; the query string is passed along.
  defp request(routes) do
    fn "GET", url, _opts ->
      uri = URI.parse(url)
      base = %URI{uri | query: nil} |> URI.to_string()
      query = URI.decode_query(uri.query || "")

      case Enum.find(routes, fn {path, _} -> path == base end) do
        {_, answer} when is_function(answer, 1) -> answer.(query)
        {_, answer} -> answer
        nil -> flunk("unexpected request #{url}")
      end
    end
  end

  defp mail(id, at, labels, body) do
    %{
      "id" => id,
      "internalDate" => Integer.to_string(at),
      "labelIds" => labels,
      "snippet" => body && String.slice(body, 0, 40),
      "payload" => %{
        "mimeType" => "text/plain",
        "headers" => [
          %{"name" => "From", "value" => "Lead <lead@example.com>"},
          %{"name" => "Subject", "value" => "Please review"}
        ],
        "body" => %{"data" => Base.url_encode64(body || "", padding: false)}
      }
    }
  end

  defp thread(id, messages), do: {:ok, %{"id" => id, "messages" => messages}}

  # Answers a thread search as Gmail does: a thread matches when one of its
  # messages matches every term, newest thread first, at most maxResults.
  defp search(threads, query, now) do
    since = DateTime.to_unix(now, :millisecond) - 7 * 86_400_000

    latest = fn messages ->
      messages |> Enum.map(&String.to_integer(&1["internalDate"])) |> Enum.max()
    end

    matches? = fn %{"labelIds" => labels, "internalDate" => at} ->
      query["q"]
      |> String.split()
      |> Enum.all?(fn
        "in:inbox" -> "INBOX" in labels
        "in:spam" -> "SPAM" in labels
        "is:important" -> "IMPORTANT" in labels
        "to:me" -> true
        "-category:" <> category -> "CATEGORY_#{String.upcase(category)}" not in labels
        "newer_than:7d" -> String.to_integer(at) >= since
        term -> flunk("unsupported Gmail search term #{term}")
      end)
    end

    threads
    |> Enum.filter(fn {_id, messages} -> Enum.any?(messages, matches?) end)
    |> Enum.sort_by(fn {_id, messages} -> latest.(messages) end, :desc)
    |> Enum.take(String.to_integer(query["maxResults"]))
    |> then(&{:ok, %{"threads" => Enum.map(&1, fn {id, _} -> %{"id" => id} end)}})
  end

  test "Gmail keeps personal and work mail without relying on importance or social labels" do
    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         refute query["q"] =~ "to:me"
         refute query["q"] =~ "is:unread"

         expected_max =
           cond do
             query["q"] =~ "in:spam" -> "10"
             query["q"] =~ "is:important" -> "15"
             query["q"] =~ "-category:updates" -> "15"
             true -> "40"
           end

         if expected_max == "40", do: refute(query["q"] =~ "-category:social")
         assert query["maxResults"] == expected_max

         {:ok,
          %{
            "threads" =>
              Enum.map(~w(open answered reopened personal social promo), &%{"id" => &1})
          }}
       end},
      {@gmail <> "/threads/open",
       thread("open", [
         mail("m1", 1_000, ~w(INBOX IMPORTANT), "Your approval is needed before Friday.")
       ])},
      {@gmail <> "/threads/answered",
       thread("answered", [
         mail("m2", 1_000, ~w(INBOX IMPORTANT), "Can you confirm?"),
         mail("m3", 2_000, ~w(SENT), "Confirmed.")
       ])},
      {@gmail <> "/threads/reopened",
       thread("reopened", [
         mail("m4", 1_000, ~w(INBOX IMPORTANT), "First question"),
         mail("m5", 2_000, ~w(SENT), "Answered."),
         mail("m6", 3_000, ~w(INBOX UNREAD IMPORTANT), "One more question about the launch.")
       ])},
      {@gmail <> "/threads/personal",
       thread("personal", [
         mail(
           "m8",
           1_000,
           ~w(INBOX),
           "Your home electricity payment failed. Pay by Friday to avoid disconnection."
         )
       ])},
      {@gmail <> "/threads/social",
       thread("social", [
         mail(
           "m9",
           1_000,
           ~w(INBOX CATEGORY_SOCIAL),
           "Confirm today whether you can collect your child tomorrow."
         )
       ])},
      {@gmail <> "/threads/promo",
       thread("promo", [mail("m7", 1_000, ~w(INBOX CATEGORY_PROMOTIONS), "Sale")])}
    ]

    assert {:ok, %{"messages" => messages, "memberRelation" => "awaiting_your_reply"},
            %{"provider_mailbox" => "member@example.com"}} =
             Source.read("gmail", request(routes), SystemsClock.utc_now())

    # Read but unanswered mail stays; a reply closes the thread until someone writes again.
    assert Enum.map(messages, & &1["messageId"]) == ["m1", "m6", "m8", "m9"]
    assert hd(messages)["context"]["text"] =~ "Your approval is needed before Friday."
    assert hd(messages)["sender"] == "Lead <lead@example.com>"
    assert hd(messages)["messageTimestamp"] == "1970-01-01T00:00:01.000Z"
  end

  test "Gmail keeps older important mail and recent personal mail under busy ordinary mail" do
    now = SystemsClock.utc_now()
    at = fn minutes -> DateTime.to_unix(now, :millisecond) - minutes * 60_000 end

    notices =
      for n <- 1..14,
          do: {"notice#{n}", [mail("n#{n}", at.(n), ~w(INBOX CATEGORY_UPDATES), "Digest #{n}")]}

    threads = [
      {"bill",
       [
         mail(
           "bill",
           at.(180),
           ~w(INBOX CATEGORY_UPDATES),
           "Your home electricity payment failed. Pay by Friday to avoid disconnection."
         )
       ]},
      {"review",
       [
         mail(
           "review",
           at.(2_880),
           ~w(INBOX IMPORTANT),
           "Please approve the permissions change before Tuesday's merge."
         )
       ]}
      | notices
    ]

    routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", &search(threads, &1, now)}
      ] ++
        Enum.map(threads, fn {id, messages} ->
          {@gmail <> "/threads/" <> id, thread(id, messages)}
        end)

    assert {:ok, %{"messages" => messages}, _} = Source.read("gmail", request(routes), now)

    # Fourteen newer notices fill all but one place of the recent window. The
    # important review is older than all of them and still comes first.
    ids = Enum.map(messages, & &1["messageId"])
    assert hd(ids) == "review"
    assert "bill" in ids
    assert length(ids) == 16
  end

  test "Gmail protects primary mail and keeps older Updates security alerts beyond 15 digests without is:important" do
    now = SystemsClock.utc_now()
    at = fn minutes -> DateTime.to_unix(now, :millisecond) - minutes * 60_000 end

    digests =
      for n <- 1..25,
          do:
            {"digest#{n}",
             [mail("d#{n}", at.(n * 10), ~w(INBOX CATEGORY_UPDATES), "Digest #{n}")]}

    threads = [
      {"security_alert",
       [
         mail(
           "sec1",
           at.(3_600),
           ~w(INBOX CATEGORY_UPDATES),
           "Security alert: new sign-in on Mac OS."
         )
       ]},
      {"primary_human",
       [
         mail(
           "human1",
           at.(5_000),
           ~w(INBOX),
           "Can you confirm whether we ship this week?"
         )
       ]}
      | digests
    ]

    routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", &search(threads, &1, now)}
      ] ++
        Enum.map(threads, fn {id, messages} ->
          {@gmail <> "/threads/" <> id, thread(id, messages)}
        end)

    assert {:ok, %{"messages" => messages}, _} = Source.read("gmail", request(routes), now)

    ids = Enum.map(messages, & &1["messageId"])
    assert hd(ids) == "human1"
    assert "sec1" in ids
    assert length(ids) == 27
  end

  test "Gmail caps combined inbox thread fetches at 40 when busy updates exceed the window" do
    now = SystemsClock.utc_now()
    at = fn minutes -> DateTime.to_unix(now, :millisecond) - minutes * 60_000 end

    digests =
      for n <- 1..50,
          do: {"d#{n}", [mail("d#{n}", at.(n), ~w(INBOX CATEGORY_UPDATES), "Digest #{n}")]}

    primary =
      {"p_old", [mail("p_old", at.(5_000), ~w(INBOX), "Direct primary note from a teammate.")]}

    threads = [primary | digests]

    routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", &search(threads, &1, now)}
      ] ++
        Enum.map(threads, fn {id, messages} ->
          {@gmail <> "/threads/" <> id, thread(id, messages)}
        end)

    assert {:ok, %{"messages" => messages} = data, subject} =
             Source.read("gmail", request(routes), now)

    ids = Enum.map(messages, & &1["messageId"])
    assert length(ids) == 40
    assert hd(ids) == "p_old"
    assert "d1" in ids
    refute "d40" in ids

    assert data[:source_truncated] == true

    {:ok, fact, warnings} =
      CommaWeb.RecommendationSourceCollector.member_fact(
        %{
          "appId" => "gmail",
          "appName" => "Gmail",
          "connectionId" => "src-gmail",
          "toolkit" => "gmail"
        },
        data,
        subject,
        now
      )

    assert fact["bound"]["truncated"] == true
    refute :member_source_truncated in warnings
  end

  test "Gmail distinguishes absent request context from genuinely empty mail" do
    read = fn threads ->
      routes =
        [
          {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
          {@gmail <> "/threads",
           {:ok,
            if(threads == [],
              do: %{},
              else: %{"threads" => Enum.map(threads, &%{"id" => elem(&1, 0)})}
            )}}
        ] ++ Enum.map(threads, fn {id, answer} -> {@gmail <> "/threads/" <> id, answer} end)

      Source.read("gmail", request(routes), SystemsClock.utc_now())
    end

    blank = thread("blank", [mail("m1", 1_000, ~w(INBOX IMPORTANT), nil)])

    readable =
      thread("readable", [mail("m2", 1_000, ~w(INBOX IMPORTANT), "Please approve the release")])

    assert {:error, :member_source_context_unavailable} = read.([{"blank", blank}])

    assert {:error, :member_source_context_unavailable} =
             read.([{"broken", {:error, {:member_provider_http, 500}}}])

    assert {:ok, %{"messages" => [%{"messageId" => "m2"}]} = partial, _} =
             read.([{"readable", readable}, {"blank", blank}])

    assert partial.source_warnings == [:member_source_context_unavailable]
    assert {:ok, %{"messages" => []}, _} = read.([])

    long =
      thread("long", [
        mail("m3", 1_000, ~w(INBOX IMPORTANT), String.duplicate("Approve release. ", 1000))
      ])

    assert {:ok, %{"messages" => [item]}, _} = read.([{"long", long}])
    assert byte_size(item["context"]["text"]) <= 1200
    assert item["context"]["truncated"]
  end

  test "Gmail ingests shared-alias group mail with recipient context and keeps attachment-only mail with a subject" do
    now = SystemsClock.utc_now()
    at = DateTime.to_unix(now, :millisecond) - 60_000

    group_mail = %{
      "id" => "support_1",
      "internalDate" => Integer.to_string(at),
      "labelIds" => ~w(INBOX UNREAD),
      "snippet" => "Found Comma on the AI Agent landscape map.",
      "payload" => %{
        "mimeType" => "text/plain",
        "headers" => [
          %{"name" => "From", "value" => "Edan <edan@agentkey.example>"},
          %{"name" => "To", "value" => "Comma Support <support@comma.surf>"},
          %{"name" => "Subject", "value" => "Partnership inquiry"}
        ],
        "body" => %{
          "data" =>
            Base.url_encode64(
              "Saw Comma on David Pawlan's AI Agent map and want to discuss password vault integration.",
              padding: false
            )
        }
      }
    }

    direct_mail = %{
      "id" => "direct_1",
      "internalDate" => Integer.to_string(at - 1_000),
      "labelIds" => ~w(INBOX),
      "snippet" => "Quick sync tomorrow?",
      "payload" => %{
        "mimeType" => "text/plain",
        "headers" => [
          %{"name" => "From", "value" => "Alice <alice@example.com>"},
          %{"name" => "To", "value" => "Member <member@example.com>"},
          %{"name" => "Subject", "value" => "Sync"}
        ],
        "body" => %{"data" => Base.url_encode64("Quick sync tomorrow?", padding: false)}
      }
    }

    attachment_only = %{
      "id" => "attach_1",
      "internalDate" => Integer.to_string(at - 2_000),
      "labelIds" => ~w(INBOX),
      "snippet" => "",
      "payload" => %{
        "mimeType" => "multipart/mixed",
        "headers" => [
          %{"name" => "From", "value" => "Billing <billing@vendor.example>"},
          %{"name" => "To", "value" => "member@example.com"},
          %{"name" => "Subject", "value" => "November invoice PDF"}
        ],
        "parts" => [
          %{
            "mimeType" => "application/pdf",
            "filename" => "invoice-2026-11.pdf",
            "body" => %{"attachmentId" => "att_1"}
          }
        ]
      }
    }

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         refute query["q"] =~ "to:me"

         if query["q"] =~ "in:inbox" and not (query["q"] =~ "is:important") do
           {:ok,
            %{
              "threads" => [
                %{"id" => "support_1"},
                %{"id" => "direct_1"},
                %{"id" => "attach_1"}
              ]
            }}
         else
           {:ok, %{"threads" => []}}
         end
       end},
      {@gmail <> "/threads/support_1", thread("support_1", [group_mail])},
      {@gmail <> "/threads/direct_1", thread("direct_1", [direct_mail])},
      {@gmail <> "/threads/attach_1", thread("attach_1", [attachment_only])}
    ]

    assert {:ok, %{"messages" => [support, direct, attach]} = data, _} =
             Source.read("gmail", request(routes), now)

    refute Map.has_key?(data, :source_warnings)

    assert support["messageId"] == "support_1"
    assert support["to"] == "Comma Support <support@comma.surf>"
    assert support["context"]["text"] =~ "to: Comma Support <support@comma.surf>"

    assert direct["messageId"] == "direct_1"
    refute Map.has_key?(direct, "to")
    refute direct["context"]["text"] =~ "to:"

    assert attach["messageId"] == "attach_1"
    assert attach["context"]["attachments"] == "unread"
    assert attach["context"]["text"] =~ "subject: November invoice PDF"
  end

  test "Gmail spam joins the inbox mail, marked as junk" do
    now = SystemsClock.utc_now()
    at = DateTime.to_unix(now, :millisecond) - 60_000

    threads = [
      {"feedback", [mail("feedback", at, ~w(INBOX), "The capture window flickers.")]},
      {"report", [mail("report", at, ~w(SPAM), "Error report: capture.diskWriteFailed")]}
    ]

    routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", &search(threads, &1, now)}
      ] ++
        Enum.map(threads, fn {id, messages} ->
          {@gmail <> "/threads/" <> id, thread(id, messages)}
        end)

    assert {:ok, %{"messages" => [feedback, report]}, _} =
             Source.read("gmail", request(routes), now)

    assert feedback["messageId"] == "feedback"
    refute feedback["memberRelation"]
    assert report["messageId"] == "report"
    assert report["memberRelation"] == "in_your_junk_folder"
    assert report["webUrl"] =~ "#spam/report"
  end

  test "Gmail rescues promotions-tab newsletters matching watched portrait entity terms while ignoring unrelated promotions" do
    now = SystemsClock.utc_now()
    at = DateTime.to_unix(now, :millisecond) - 60_000

    dex =
      mail(
        "dex_373",
        at,
        ~w(INBOX CATEGORY_PROMOTIONS),
        "DEX Weekly #373 featured Medalsmith by dingyi."
      )

    sale =
      mail(
        "sale_promo",
        at,
        ~w(INBOX CATEGORY_PROMOTIONS),
        "50% off summer sale on shoes!"
      )

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         cond do
           query["q"] =~ "category:promotions" and not (query["q"] =~ "-category:promotions") ->
             assert query["q"] =~ ~s("Medalsmith")
             assert query["maxResults"] == "5"
             {:ok, %{"threads" => [%{"id" => "dex_373"}, %{"id" => "sale_promo"}]}}

           true ->
             {:ok, %{"threads" => []}}
         end
       end},
      {@gmail <> "/threads/dex_373", thread("dex_373", [dex])},
      {@gmail <> "/threads/sale_promo", thread("sale_promo", [sale])}
    ]

    assert {:ok, %{"messages" => [rescued]}, _} =
             Source.read("gmail", request(routes), now, targets: %{"terms" => ["Medalsmith"]})

    assert rescued["messageId"] == "dex_373"
    assert rescued["memberRelation"] == "mentions_your_work"
  end

  test "Calendar keeps the coming week's self attendance and excludes declined, cancelled, and unrelated events" do
    event = %{
      "id" => "e1",
      "status" => "confirmed",
      "htmlLink" => "https://calendar.google.com/event/e1",
      "attendees" => [%{"self" => true, "responseStatus" => "accepted"}]
    }

    routes = [
      {@calendar, {:ok, %{"id" => "member@example.com"}}},
      {@calendar <> "/events",
       fn query ->
         assert query["maxResults"] == "40"
         {:ok, from, _} = DateTime.from_iso8601(query["timeMin"])
         {:ok, to, _} = DateTime.from_iso8601(query["timeMax"])
         assert DateTime.diff(to, from) == 7 * 86_400

         {:ok,
          %{
            "items" => [
              event,
              Map.put(event, "status", "cancelled"),
              Map.put(event, "attendees", [%{"self" => true, "responseStatus" => "declined"}]),
              Map.put(event, "attendees", [])
            ]
          }}
       end}
    ]

    assert {:ok, %{"items" => [%{"id" => "e1"}]},
            %{"provider_calendar_id" => "member@example.com"}} =
             Source.read("googlecalendar", request(routes), SystemsClock.utc_now())
  end

  test "Drive requires verified ownership, not mere visibility or sharing" do
    file = %{
      "id" => "d1",
      "webViewLink" => "https://drive.google.com/open?id=d1",
      "owners" => [%{"permissionId" => "owner"}]
    }

    routes = [
      {@drive <> "/about", {:ok, %{"user" => %{"permissionId" => "owner"}}}},
      {@drive <> "/files",
       fn query ->
         if query["q"] =~ "'me' in owners" do
           assert query["fields"] ==
                    "files(id,name,webViewLink,modifiedTime,owners(permissionId),trashed,description)"

           {:ok,
            %{
              "files" => [
                file,
                Map.put(file, "owners", [%{"permissionId" => "someone-else"}]),
                Map.put(file, "trashed", true)
              ]
            }}
         else
           {:ok, %{"files" => []}}
         end
       end}
    ]

    assert {:ok, %{"files" => [%{"id" => "d1"}]}, _} =
             Source.read("googledrive", request(routes), SystemsClock.utc_now())

    assert {:error, :denied} =
             Source.read(
               "googledrive",
               fn _, _, _ -> {:error, :denied} end,
               SystemsClock.utc_now()
             )
  end

  test "Drive adds open comments by others that mention the member" do
    comment = fn id, content, extra ->
      Map.merge(%{"id" => id, "content" => content, "author" => %{"me" => false}}, extra)
    end

    routes = [
      {@drive <> "/about",
       {:ok, %{"user" => %{"permissionId" => "owner", "emailAddress" => "Member@Example.com"}}}},
      {@drive <> "/files",
       fn query ->
         if query["q"] =~ "'me' in owners" do
           {:ok, %{"files" => []}}
         else
           assert query["pageSize"] == "5"

           {:ok,
            %{
              "files" => [
                %{
                  "id" => "plan",
                  "name" => "Launch plan",
                  "webViewLink" => "https://docs.google.com/document/d/plan/edit?usp=drivesdk"
                },
                %{
                  "id" => "gone",
                  "name" => "Gone",
                  "webViewLink" => "https://drive.google.com/gone"
                }
              ]
            }}
         end
       end},
      {@drive <> "/files/plan/comments",
       fn query ->
         assert is_binary(query["startModifiedTime"])
         assert query["fields"] =~ "comments("

         {:ok,
          %{
            "comments" => [
              comment.("c1", "+member@example.com can you check the rollout dates?", %{}),
              comment.("c2", "+member@example.com old question", %{"resolved" => true}),
              comment.("c3", "Note to self +member@example.com", %{"author" => %{"me" => true}}),
              comment.("c4", "Unrelated comment", %{})
            ]
          }}
       end},
      {@drive <> "/files/gone/comments", {:error, {:member_provider_http, 404}}}
    ]

    assert {:ok, %{"files" => [mention]}, _} =
             Source.read("googledrive", request(routes), SystemsClock.utc_now())

    assert mention["memberRelation"] == "mentioned_you"
    assert mention["name"] == "Launch plan"

    assert mention["webViewLink"] ==
             "https://docs.google.com/document/d/plan/edit?usp=drivesdk&disco=c1"

    assert mention["context"]["text"] =~ "can you check the rollout dates?"
  end

  test "Gmail own_sent_messages reads bounded 30-day sent metadata deduplicated by thread" do
    now = SystemsClock.utc_now()

    sent_msg = fn id, thread_id, at, labels, subject, to, snippet ->
      %{
        "id" => id,
        "threadId" => thread_id,
        "internalDate" => Integer.to_string(at),
        "labelIds" => labels,
        "snippet" => snippet,
        "payload" => %{
          "headers" => [
            %{"name" => "Subject", "value" => subject},
            %{"name" => "To", "value" => to}
          ]
        }
      }
    end

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "kai@example.com"}}},
      {@gmail <> "/messages",
       fn query ->
         assert query["q"] == "in:sent newer_than:30d"
         assert query["maxResults"] == "25"

         {:ok,
          %{
            "messages" => [
              %{"id" => "s1"},
              %{"id" => "s2"},
              %{"id" => "s3"},
              %{"id" => "draft1"}
            ]
          }}
       end},
      {@gmail <> "/messages/s1",
       fn query ->
         assert query["format"] == "metadata"

         {:ok,
          sent_msg.(
            "s1",
            "t1",
            1_000,
            ~w(SENT),
            "Re: App Store review for PinShot",
            "Apple Review <review@apple.com>",
            "Uploaded build 142 with updated entitlements."
          )}
       end},
      {@gmail <> "/messages/s2",
       {:ok,
        sent_msg.(
          "s2",
          "t1",
          2_000,
          ~w(SENT),
          "Re: App Store review for PinShot",
          "Apple Review <review@apple.com>",
          "Follow-up: confirmed signing cert."
        )}},
      {@gmail <> "/messages/s3",
       {:ok,
        sent_msg.(
          "s3",
          "t2",
          1_500,
          ~w(SENT),
          "Enterprise MSA redlines",
          "legal@acme.example",
          "Attached our redlined MSA for Q4 renewal."
        )}},
      {@gmail <> "/messages/draft1",
       {:ok, sent_msg.("draft1", "t3", 3_000, ~w(SENT DRAFT), "Unsent draft", "a@b.com", "wip")}}
    ]

    assert {:ok, items, %{"provider_mailbox" => "kai@example.com"}} =
             Source.own_sent_messages(request(routes), now)

    assert Enum.map(items, & &1["subject"]) == [
             "Re: App Store review for PinShot",
             "Enterprise MSA redlines"
           ]

    assert hd(items)["snippet"] =~ "confirmed signing cert"
    assert hd(items)["to"] == "Apple Review <review@apple.com>"
    assert hd(items)["url"] == "https://mail.google.com/mail/?authuser=kai%40example.com#sent/s2"
  end

  test "Gmail ignores unsent DRAFT messages when deciding whether the member already replied" do
    now = SystemsClock.utc_now()
    at = DateTime.to_unix(now, :millisecond) - 60_000

    peer_msg = %{
      "id" => "m_peer",
      "internalDate" => Integer.to_string(at - 10_000),
      "labelIds" => ~w(INBOX UNREAD),
      "snippet" => "Can you confirm the SOC2 deadline?",
      "payload" => %{
        "mimeType" => "text/plain",
        "headers" => [
          %{"name" => "From", "value" => "Alice <alice@example.com>"},
          %{"name" => "To", "value" => "member@example.com"},
          %{"name" => "Subject", "value" => "SOC2 confirmation"}
        ],
        "body" => %{
          "data" => Base.url_encode64("Can you confirm the SOC2 deadline?", padding: false)
        }
      }
    }

    unsent_draft = %{
      "id" => "m_draft",
      "internalDate" => Integer.to_string(at),
      "labelIds" => ~w(DRAFT),
      "snippet" => "Sure, let me check...",
      "payload" => %{
        "mimeType" => "text/plain",
        "headers" => [
          %{"name" => "From", "value" => "member@example.com"},
          %{"name" => "To", "value" => "Alice <alice@example.com>"},
          %{"name" => "Subject", "value" => "Re: SOC2 confirmation"}
        ],
        "body" => %{"data" => Base.url_encode64("Sure, let me check...", padding: false)}
      }
    }

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         if query["q"] =~ "in:inbox" and not (query["q"] =~ "is:important") do
           {:ok, %{"threads" => [%{"id" => "t_draft"}]}}
         else
           {:ok, %{"threads" => []}}
         end
       end},
      {@gmail <> "/threads/t_draft", thread("t_draft", [peer_msg, unsent_draft])}
    ]

    assert {:ok, %{"messages" => [item]}, _} = Source.read("gmail", request(routes), now)
    assert item["messageId"] == "m_peer"
    assert item["subject"] == "SOC2 confirmation"
  end
end
