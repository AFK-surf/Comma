defmodule CommaWeb.RecommendationGoogleMemberSourceTest do
  require SystemsRuntime.Proc
  use SystemsClock.Case, async: true
  alias CommaWeb.RecommendationGoogleMemberSource, as: Source

  @gmail "https://gmail.googleapis.com/gmail/v1/users/me"
  @calendar "https://www.googleapis.com/calendar/v3/calendars/primary"
  @drive "https://www.googleapis.com/drive/v3"

  # Answers official API requests by URL path; the query string is passed along.
  defp request(routes, opts_recorder \\ nil) do
    fn "GET", url, opts ->
      if is_function(opts_recorder, 2), do: opts_recorder.(url, opts)
      uri = URI.parse(url)
      base = %URI{uri | query: nil} |> URI.to_string()
      query = URI.decode_query(uri.query || "")

      case Enum.find(routes, fn {path, _} -> path == base end) do
        {_, answer} when is_function(answer, 1) -> answer.(query)
        {_, answer} -> answer
        nil when base == @gmail <> "/messages" -> {:ok, %{"messages" => []}}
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

  defp list_entries(query, unread_pairs, sent_pairs) do
    pairs = if query["q"] =~ "is:unread", do: unread_pairs, else: sent_pairs

    {:ok,
     %{"messages" => Enum.map(pairs, fn {mid, tid} -> %{"id" => mid, "threadId" => tid} end)}}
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

    assert {:error, {:member_provider_http, 500}} =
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

  test "Gmail promotions rescue includes >5 work terms and interest terms within encoded query budget" do
    now = SystemsClock.utc_now()
    at = DateTime.to_unix(now, :millisecond) - 60_000
    test_pid = self()

    work_terms = for i <- 1..14, do: "WorkTerm#{i}"
    interest_terms = ["InterestAlpha", "InterestBeta"]

    targets = %{
      "work_terms" => work_terms,
      "interest_terms" => interest_terms,
      "terms" => work_terms ++ interest_terms
    }

    sixth_mail =
      mail(
        "sixth_work",
        at,
        ~w(INBOX CATEGORY_PROMOTIONS),
        "WorkTerm6 release digest is out."
      )

    interest_mail =
      mail(
        "interest_hit",
        at,
        ~w(INBOX CATEGORY_PROMOTIONS),
        "InterestAlpha new kit announcement."
      )

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         cond do
           query["q"] =~ "category:promotions" and not (query["q"] =~ "-category:promotions") ->
             send(test_pid, {:promo_query, query["q"], query["maxResults"]})
             {:ok, %{"threads" => [%{"id" => "sixth_work"}, %{"id" => "interest_hit"}]}}

           true ->
             {:ok, %{"threads" => []}}
         end
       end},
      {@gmail <> "/threads/sixth_work", thread("sixth_work", [sixth_mail])},
      {@gmail <> "/threads/interest_hit", thread("interest_hit", [interest_mail])}
    ]

    assert {:ok, %{"messages" => rescued}, _} =
             Source.read("gmail", request(routes), now, targets: targets)

    assert_received {:promo_query, promo_q, "5"}
    assert promo_q =~ ~s("WorkTerm6")
    assert promo_q =~ ~s("WorkTerm14")
    assert promo_q =~ ~s("InterestAlpha")
    assert promo_q =~ ~s("InterestBeta")
    assert byte_size(URI.encode_www_form(promo_q)) <= 900

    ids = Enum.map(rescued, & &1["messageId"])
    assert "sixth_work" in ids
    assert "interest_hit" in ids
  end

  test "Gmail promotions rescue enforces 900-byte encoded query budget on multi-byte terms while preserving both work and interest terms" do
    now = SystemsClock.utc_now()
    test_pid = self()

    work_terms = for i <- 1..20, do: "清结算核心网关服务模块项目#{i}"
    interest_terms = for i <- 1..5, do: "定制机械键盘键帽套件#{i}"

    targets = %{
      "work_terms" => work_terms,
      "interest_terms" => interest_terms,
      "terms" => work_terms ++ interest_terms
    }

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         if query["q"] =~ "category:promotions" and not (query["q"] =~ "-category:promotions") do
           send(test_pid, {:promo_multibyte_query, query["q"]})
         end

         {:ok, %{"threads" => []}}
       end}
    ]

    assert {:ok, %{"messages" => []}, _} =
             Source.read("gmail", request(routes), now, targets: targets)

    assert_received {:promo_multibyte_query, promo_q}
    assert byte_size(URI.encode_www_form(promo_q)) <= 900
    assert promo_q =~ ~s("清结算核心网关服务模块项目1")
    assert promo_q =~ ~s("定制机械键盘键帽套件1")
    refute promo_q =~ ~s("清结算核心网关服务模块项目20")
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

  test "Calendar admits the owner's own birthday/anniversary events with sanitized properties and excludes contact birthdays" do
    self_birthday = %{
      "id" => "bday-self",
      "status" => "confirmed",
      "eventType" => "birthday",
      "summary" => "Happy birthday!",
      "htmlLink" => "https://calendar.google.com/event/bday-self",
      "start" => %{"date" => "2026-12-28"},
      "end" => %{"date" => "2026-12-29"},
      "birthdayProperties" => %{"type" => "self"}
    }

    own_anniversary = %{
      "id" => "anniv-own",
      "status" => "confirmed",
      "eventType" => "birthday",
      "summary" => "Wedding Anniversary",
      "htmlLink" => "https://calendar.google.com/event/anniv-own",
      "start" => %{"date" => "2026-12-29"},
      "end" => %{"date" => "2026-12-30"},
      "organizer" => %{"self" => true},
      "birthdayProperties" => %{"type" => "custom", "customTypeName" => "Wedding"}
    }

    manual_family_bday = %{
      "id" => "bday-family-manual",
      "status" => "confirmed",
      "eventType" => "birthday",
      "summary" => "Mom's Birthday",
      "htmlLink" => "https://calendar.google.com/event/bday-family-manual",
      "start" => %{"date" => "2026-12-30"},
      "end" => %{"date" => "2026-12-31"},
      "organizer" => %{"self" => true},
      "birthdayProperties" => %{"type" => "birthday"}
    }

    contact_birthday = %{
      "id" => "bday-contact",
      "status" => "confirmed",
      "eventType" => "birthday",
      "summary" => "Alex's birthday",
      "htmlLink" => "https://calendar.google.com/event/bday-contact",
      "start" => %{"date" => "2026-12-28"},
      "end" => %{"date" => "2026-12-29"},
      "birthdayProperties" => %{"type" => "birthday", "contact" => "people/c12345"}
    }

    contact_linked_self = %{
      "id" => "bday-contact-linked",
      "status" => "confirmed",
      "eventType" => "birthday",
      "summary" => "Contact record",
      "htmlLink" => "https://calendar.google.com/event/bday-contact-linked",
      "start" => %{"date" => "2026-12-28"},
      "end" => %{"date" => "2026-12-29"},
      "birthdayProperties" => %{"type" => "self", "contact" => "people/c99999"}
    }

    timed_meeting = %{
      "id" => "meet-1",
      "status" => "confirmed",
      "eventType" => "default",
      "summary" => "Weekly sync",
      "htmlLink" => "https://calendar.google.com/event/meet-1",
      "start" => %{"dateTime" => "2026-12-28T10:00:00Z"},
      "end" => %{"dateTime" => "2026-12-28T10:30:00Z"},
      "organizer" => %{"self" => true}
    }

    ooo_event = %{
      "id" => "ooo-1",
      "status" => "confirmed",
      "eventType" => "outOfOffice",
      "summary" => "Out of office",
      "htmlLink" => "https://calendar.google.com/event/ooo-1",
      "start" => %{"dateTime" => "2026-12-29T09:00:00Z"},
      "end" => %{"dateTime" => "2026-12-31T18:00:00Z"},
      "organizer" => %{"self" => true}
    }

    focus_event = %{
      "id" => "focus-1",
      "status" => "confirmed",
      "eventType" => "focusTime",
      "summary" => "Focus time",
      "htmlLink" => "https://calendar.google.com/event/focus-1",
      "organizer" => %{"self" => true}
    }

    routes = [
      {@calendar, {:ok, %{"id" => "member@example.com"}}},
      {@calendar <> "/events",
       {:ok,
        %{
          "items" => [
            self_birthday,
            own_anniversary,
            manual_family_bday,
            contact_birthday,
            contact_linked_self,
            timed_meeting,
            ooo_event,
            focus_event
          ]
        }}}
    ]

    assert {:ok, %{"items" => items}, _} =
             Source.read("googlecalendar", request(routes), ~U[2026-12-28 01:00:00Z])

    by_id = Map.new(items, &{&1["id"], &1})

    assert Map.keys(by_id) |> Enum.sort() ==
             ~w(anniv-own bday-family-manual bday-self meet-1 ooo-1)

    assert by_id["ooo-1"]["eventType"] == "outOfOffice"
    refute Map.has_key?(by_id["ooo-1"], "birthdayProperties")

    assert by_id["bday-self"]["allDay"] == true
    assert by_id["bday-self"]["eventType"] == "birthday"
    assert by_id["bday-self"]["birthdayProperties"] == %{"type" => "self"}

    assert by_id["anniv-own"]["allDay"] == true
    assert by_id["anniv-own"]["eventType"] == "birthday"

    assert by_id["anniv-own"]["birthdayProperties"] == %{
             "type" => "custom",
             "customTypeName" => "Wedding"
           }

    assert by_id["bday-family-manual"]["birthdayProperties"] == %{"type" => "birthday"}

    # Existing timed default events keep their exact key shape with zero churn.
    refute Map.has_key?(by_id["meet-1"], "allDay")
    refute Map.has_key?(by_id["meet-1"], "eventType")
    refute Map.has_key?(by_id["meet-1"], "birthdayProperties")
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

  test "Gmail rescues unread non-inbox replies on sent threads via message-level intersection, reuses inbox threads, and enforces strict thread validation" do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    at = fn minutes -> now_ms - minutes * 60_000 end
    cutoff_ms = now_ms - 7 * 86_400_000
    counter = start_supervised!({Agent, fn -> %{} end})

    bump = fn id ->
      Agent.update(counter, &Map.update(&1, id, 1, fn n -> n + 1 end))
    end

    blank_subj_reply =
      put_in(
        mail("r_blank", at.(5), ~w(UNREAD Label_Support), "Your SpaceXSI ticket was updated."),
        ["payload", "headers"],
        [
          %{"name" => "From", "value" => "Sam <support@x.ai>"},
          %{"name" => "Subject", "value" => "   "}
        ]
      )

    draft_no_ts = %{
      "id" => "d_nots",
      "labelIds" => ~w(DRAFT)
    }

    routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn query ->
         cond do
           String.contains?(query["q"], " category:promotions ") ->
             {:ok, %{"threads" => [%{"id" => "t_ok"}]}}

           query["q"] =~ "in:spam" ->
             {:ok, %{"threads" => [%{"id" => "t_ok"}, %{"id" => "t_spam"}]}}

           query["q"] =~ "in:inbox" and not (query["q"] =~ "is:important") ->
             {:ok, %{"threads" => [%{"id" => "t_mixed"}, %{"id" => "t_in_readable"}]}}

           true ->
             {:ok, %{"threads" => []}}
         end
       end},
      {@gmail <> "/messages",
       fn query ->
         cond do
           query["q"] =~ "is:unread" ->
             assert query["maxResults"] == "200"
             terms = String.split(query["q"])
             assert "-in:inbox" in terms
             assert "-in:spam" in terms
             assert "-in:trash" in terms
             assert "-in:sent" in terms
             assert "-in:drafts" in terms
             assert "-in:chats" in terms
             assert "-category:promotions" in terms
             assert "-is:muted" in terms
             assert "-in:snoozed" in terms
             assert "newer_than:7d" in terms

             muted_or_snoozed =
               if("-is:muted" in terms, do: [], else: ["t_muted"]) ++
                 if("-in:snoozed" in terms, do: [], else: ["t_snoozed"])

             unread_pairs =
               Enum.map(muted_or_snoozed, &{"r_" <> &1, &1}) ++
                 [
                   {"r_blank", "t_ok"},
                   {"mx_3", "t_mixed"},
                   {"ir_2", "t_in_readable"},
                   {"u_1", "t_unsent"},
                   {"di_2", "t_draft_ignored"},
                   {"pg_2", "t_paginated"},
                   {"tl_2", "t_trashed_latest"},
                   {"st_2", "t_sent_trash"},
                   {"tie_2", "t_sent_tie"},
                   {"rt_2", "t_read_tie"},
                   {"bt_2", "t_bad_ts"},
                   {"bl_2", "t_bad_labels"},
                   {"bm_2", "t_bad_mtid"},
                   {"pr_2", "t_promo"},
                   {"sp_2", "t_spam"},
                   {"rd_2", "t_read"},
                   {"ol_2", "t_old"},
                   {"ii_2", "t_in_inbox"}
                 ]

             {:ok,
              %{
                "nextPageToken" => "more-unread",
                "messages" =>
                  Enum.map(unread_pairs, fn {mid, tid} -> %{"id" => mid, "threadId" => tid} end)
              }}

           query["q"] =~ "in:sent" ->
             assert query["maxResults"] == "200"
             assert query["q"] == "in:sent newer_than:30d"

             sent_pairs = [
               {"s_muted", "t_muted"},
               {"s_snoozed", "t_snoozed"},
               {"s_ok", "t_ok"},
               {"mx_2", "t_mixed"},
               {"ir_1", "t_in_readable"},
               {"di_1", "t_draft_ignored"},
               {"pg_1", "t_paginated"},
               {"st_1", "t_sent_trash"},
               {"tie_1", "t_sent_tie"},
               {"rt_1", "t_read_tie"},
               {"bt_1", "t_bad_ts"},
               {"bl_1", "t_bad_labels"}
             ]

             {:ok,
              %{
                "nextPageToken" => "more-sent",
                "messages" =>
                  Enum.map(sent_pairs, fn {mid, tid} -> %{"id" => mid, "threadId" => tid} end)
              }}
         end
       end},
      {@gmail <> "/threads/t_ok",
       fn _ ->
         bump.("t_ok")

         thread("t_ok", [
           Map.put(mail("s_ok", at.(60), ~w(SENT), "Ticket please"), "threadId", "t_ok"),
           Map.put(blank_subj_reply, "threadId", "t_ok")
         ])
       end},
      {@gmail <> "/threads/t_mixed",
       fn _ ->
         bump.("t_mixed")

         thread("t_mixed", [
           mail("mx_1", at.(90), ~w(INBOX), "Initial inbox mail"),
           mail("mx_2", at.(60), ~w(SENT), "My reply"),
           mail("mx_3", at.(4), ~w(UNREAD Label_Filtered), "Filtered follow-up")
         ])
       end},
      {@gmail <> "/threads/t_in_readable",
       fn _ ->
         bump.("t_in_readable")

         thread("t_in_readable", [
           mail("ir_1", at.(60), ~w(SENT), "Ping"),
           mail("ir_2", at.(3), ~w(INBOX UNREAD), "Still in inbox")
         ])
       end},
      {@gmail <> "/threads/t_draft_ignored",
       thread("t_draft_ignored", [
         mail("di_1", at.(60), ~w(SENT), "Ping"),
         mail("di_2", at.(10), ~w(UNREAD Label_Work), "Real reply"),
         draft_no_ts
       ])},
      {@gmail <> "/threads/t_paginated",
       {:ok,
        %{
          "id" => "t_paginated",
          "nextPageToken" => "p2",
          "messages" => [
            mail("pg_1", at.(60), ~w(SENT), "Ping"),
            mail("pg_2", at.(10), ~w(UNREAD), "Reply")
          ]
        }}},
      {@gmail <> "/threads/t_trashed_latest",
       thread("t_trashed_latest", [
         mail("tl_1", at.(60), ~w(SENT), "Ping"),
         mail("tl_2", at.(20), ~w(UNREAD), "Older reply"),
         mail("tl_3", at.(10), ~w(TRASH), "Deleted newer reply")
       ])},
      {@gmail <> "/threads/t_sent_trash",
       thread("t_sent_trash", [
         mail("st_1", at.(60), ~w(SENT TRASH), "Trashed sent"),
         mail("st_2", at.(10), ~w(UNREAD), "Reply")
       ])},
      {@gmail <> "/threads/t_sent_tie",
       thread("t_sent_tie", [
         mail("tie_1", at.(60), ~w(SENT), "Initial"),
         mail("tie_2", at.(10), ~w(UNREAD), "Reply"),
         mail("tie_3", at.(10), ~w(SENT), "Simultaneous sent")
       ])},
      {@gmail <> "/threads/t_read_tie",
       thread("t_read_tie", [
         mail("rt_1", at.(60), ~w(SENT), "Initial"),
         mail("rt_2", at.(10), ~w(UNREAD), "Unread"),
         mail("rt_3", at.(10), ~w(Label_Work), "Read tie")
       ])},
      {@gmail <> "/threads/t_bad_ts",
       thread("t_bad_ts", [
         mail("bt_1", at.(60), ~w(SENT), "Initial"),
         Map.put(mail("bt_2", at.(10), ~w(UNREAD), "Reply"), "internalDate", "0")
       ])},
      {@gmail <> "/threads/t_bad_labels",
       thread("t_bad_labels", [
         mail("bl_1", at.(60), ~w(SENT), "Initial"),
         Map.delete(mail("bl_2", at.(10), ~w(UNREAD), "Reply"), "labelIds")
       ])},
      {@gmail <> "/threads/t_spam",
       thread("t_spam", [
         mail("sp_1", at.(60), ~w(SENT), "Initial"),
         mail("sp_2", at.(5), ~w(UNREAD SPAM), "Spam reply")
       ])}
    ]

    assert {:ok, data, subject} =
             Source.read("gmail", request(routes), now, targets: %{"terms" => ["SpaceXSI"]})

    # t_ok, t_mixed, t_in_readable are each fetched exactly once (no double-fetch or promo/spam duplicate).
    counts = Agent.get(counter, & &1)
    assert counts["t_ok"] == 1
    assert counts["t_mixed"] == 1
    assert counts["t_in_readable"] == 1
    assert data[:source_lanes] == ["gmail_sent_replies"]

    by_id = Map.new(data["messages"], &{&1["messageId"], &1})
    assert Enum.sort(Map.keys(by_id)) == ~w(di_2 ir_2 mx_3 r_blank sp_2)

    assert by_id["r_blank"]["memberRelation"] == "replied_in_your_thread"
    assert by_id["r_blank"]["memberLane"] == "gmail_sent_replies"

    assert by_id["r_blank"]["webUrl"] ==
             "https://mail.google.com/mail/?authuser=member%40example.com#all/r_blank"

    assert by_id["r_blank"]["subject"] == "Your SpaceXSI ticket was updated."
    assert by_id["mx_3"]["memberRelation"] == "replied_in_your_thread"
    assert by_id["di_2"]["memberRelation"] == "replied_in_your_thread"
    assert by_id["sp_2"]["memberRelation"] == "in_your_junk_folder"

    # Collector strips memberLane, keeps primary bound untouched, and preserves gmail_sent_replies lane.
    {:ok, fact, _warnings} =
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

    assert fact["lanes"] == ["gmail_sent_replies"]
    assert Enum.all?(fact["data"]["messages"], &(not Map.has_key?(&1, "memberLane")))

    refute CommaWeb.ProactiveEvidence.unfurl_allowed_matter?(%{
             "toolkit" => "slack",
             "relationship" => "mentioned_you",
             "members" => [
               %{"toolkit" => "gmail", "relationship" => "replied_in_your_thread"}
             ]
           })

    # Second batch: mismatched threadId, excluded labels, read, >7d cutoff, overflow ts,
    # and malformed MIME/headers on any message are rejected without breaking a healthy inbox;
    # empty messages.list without "messages" key still stamps lane_baselines.
    routes2 = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t_in_healthy"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t_in_healthy",
       thread("t_in_healthy", [mail("ih_1", at.(2), ~w(INBOX UNREAD), "Healthy inbox")])},
      {@gmail <> "/messages",
       fn query ->
         list_entries(
           query,
           [
             {"bm_2", "t_bad_mtid"},
             {"pr_2", "t_promo"},
             {"ch_2", "t_chat"},
             {"rd_2", "t_read"},
             {"ol_2", "t_old"},
             {"ov_2", "t_overflow_ts"},
             {"stn_2", "t_sent_trash_new"},
             {"bb_2", "t_bad_body"},
             {"bsh_2", "t_bad_sent_hdr"},
             {"btf_3", "t_bad_tie_first_hdr"}
           ],
           [
             {"bm_1", "t_bad_mtid"},
             {"pr_1", "t_promo"},
             {"ch_1", "t_chat"},
             {"rd_1", "t_read"},
             {"ol_1", "t_old"},
             {"ov_1", "t_overflow_ts"},
             {"stn_1", "t_sent_trash_new"},
             {"bb_1", "t_bad_body"},
             {"bsh_1", "t_bad_sent_hdr"},
             {"btf_1", "t_bad_tie_first_hdr"}
           ]
         )
       end},
      {@gmail <> "/threads/t_bad_mtid",
       thread("t_bad_mtid", [
         mail("bm_1", at.(60), ~w(SENT), "Initial"),
         Map.put(mail("bm_2", at.(10), ~w(UNREAD), "Reply"), "threadId", "wrong")
       ])},
      {@gmail <> "/threads/t_promo",
       thread("t_promo", [
         mail("pr_1", at.(60), ~w(SENT), "Initial"),
         mail("pr_2", at.(10), ~w(UNREAD CATEGORY_PROMOTIONS), "Promo")
       ])},
      {@gmail <> "/threads/t_chat",
       thread("t_chat", [
         mail("ch_1", at.(60), ~w(SENT), "Initial"),
         mail("ch_2", at.(10), ~w(UNREAD CHAT), "Chat")
       ])},
      {@gmail <> "/threads/t_read",
       thread("t_read", [
         mail("rd_1", at.(60), ~w(SENT), "Initial"),
         mail("rd_2", at.(10), ~w(Label_Work), "Already read")
       ])},
      {@gmail <> "/threads/t_old",
       thread("t_old", [
         mail("ol_1", cutoff_ms - 60_000, ~w(SENT), "Initial"),
         mail("ol_2", cutoff_ms - 1, ~w(UNREAD), "Too old")
       ])},
      {@gmail <> "/threads/t_overflow_ts",
       thread("t_overflow_ts", [
         mail("ov_1", at.(60), ~w(SENT), "Initial"),
         Map.put(
           mail("ov_2", at.(10), ~w(UNREAD), "Overflow ts"),
           "internalDate",
           "99999999999999999999"
         )
       ])},
      {@gmail <> "/threads/t_sent_trash_new",
       thread("t_sent_trash_new", [
         mail("stn_1", at.(60), ~w(SENT), "Initial"),
         mail("stn_2", at.(20), ~w(UNREAD), "Reply"),
         mail("stn_3", at.(10), ~w(SENT TRASH), "Newer sent trash")
       ])},
      {@gmail <> "/threads/t_bad_body",
       thread("t_bad_body", [
         mail("bb_1", at.(60), ~w(SENT), "Initial"),
         Map.put(mail("bb_2", at.(10), ~w(UNREAD), "Reply"), "payload", %{
           "mimeType" => "text/plain",
           "headers" => [],
           "body" => "bad"
         })
       ])},
      {@gmail <> "/threads/t_bad_sent_hdr",
       thread("t_bad_sent_hdr", [
         put_in(mail("bsh_1", at.(60), ~w(SENT), "Initial"), ["payload", "headers"], ["oops"]),
         mail("bsh_2", at.(10), ~w(UNREAD), "Reply")
       ])},
      {@gmail <> "/threads/t_bad_tie_first_hdr",
       thread("t_bad_tie_first_hdr", [
         mail("btf_1", at.(60), ~w(SENT), "Initial"),
         put_in(mail("btf_2", at.(10), ~w(UNREAD), "Tie first"), ["payload", "headers"], ["oops"]),
         mail("btf_3", at.(10), ~w(UNREAD), "Tie second clean")
       ])}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "ih_1"}]} = data2, _} =
             Source.read("gmail", request(routes2), now)

    assert data2[:source_lanes] == ["gmail_sent_replies"]

    # Nested malformed MIME body and non-string snippet also skip cleanly alongside a healthy inbox.
    routes2b = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t_in_h2"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t_in_h2",
       thread("t_in_h2", [mail("ih_2", at.(2), ~w(INBOX UNREAD), "Healthy 2")])},
      {@gmail <> "/messages",
       fn q ->
         list_entries(
           q,
           [
             {"nb_2", "t_nested_bad"},
             {"bs_2", "t_bad_snippet"},
             {"st_r", "t_stale_sent"},
             {"ul_r_old", "t_unlisted_newest"}
           ],
           [
             {"nb_1", "t_nested_bad"},
             {"bs_1", "t_bad_snippet"},
             {"st_s_trashed", "t_stale_sent"},
             {"ul_s", "t_unlisted_newest"}
           ]
         )
       end},
      {@gmail <> "/threads/t_nested_bad",
       thread("t_nested_bad", [
         mail("nb_1", at.(60), ~w(SENT), "Initial"),
         Map.put(mail("nb_2", at.(10), ~w(UNREAD), "Reply"), "payload", %{
           "mimeType" => "multipart/alternative",
           "parts" => [%{"mimeType" => "text/plain", "body" => "bad"}]
         })
       ])},
      {@gmail <> "/threads/t_bad_snippet",
       thread("t_bad_snippet", [
         mail("bs_1", at.(60), ~w(SENT), "Initial"),
         Map.put(mail("bs_2", at.(10), ~w(UNREAD), "Reply"), "snippet", 123)
       ])},
      {@gmail <> "/threads/t_stale_sent",
       thread("t_stale_sent", [
         mail("st_s_year_old", now_ms - 365 * 86_400_000, ~w(SENT), "Year-old unlisted sent"),
         mail("st_s_trashed", at.(60), ~w(SENT TRASH), "Recent listed sent now trashed"),
         mail("st_r", at.(10), ~w(UNREAD Label_Work), "Reply")
       ])},
      {@gmail <> "/threads/t_unlisted_newest",
       thread("t_unlisted_newest", [
         mail("ul_s", at.(60), ~w(SENT), "Sent"),
         mail("ul_r_old", at.(20), ~w(UNREAD Label_Work), "Listed older unread"),
         mail("ul_r_new", at.(5), ~w(UNREAD Label_Work), "Unlisted newest unread")
       ])}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "ih_2"}]} = data2b, _} =
             Source.read("gmail", request(routes2b), now)

    assert data2b[:source_lanes] == ["gmail_sent_replies"]

    empty_routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads", {:ok, %{}}},
      {@gmail <> "/messages", {:ok, %{"resultSizeEstimate" => 0}}}
    ]

    assert {:ok, %{"messages" => []} = empty_data, _} =
             Source.read("gmail", request(empty_routes), now)

    assert empty_data[:source_lanes] == ["gmail_sent_replies"]

    # Third batch: 12 all-ok candidates cap at 10 fetches and stamp lane; malformed payload header is skipped.
    cap_counter = start_supervised!({Agent, fn -> 0 end}, id: :cap_counter)
    twelve = Enum.map(1..12, &"ok_#{&1}")

    cap_routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", {:ok, %{}}},
        {@gmail <> "/messages",
         fn q ->
           list_entries(
             q,
             Enum.map(twelve, &{"r_" <> &1, &1}),
             Enum.map(twelve, &{"s_" <> &1, &1})
           )
         end}
      ] ++
        Enum.map(twelve, fn id ->
          {@gmail <> "/threads/" <> id,
           fn _ ->
             Agent.update(cap_counter, &(&1 + 1))

             if id == "ok_10" do
               thread(id, [
                 mail("s_" <> id, at.(60), ~w(SENT), "Ping"),
                 put_in(mail("r_" <> id, at.(5), ~w(UNREAD), "Bad hdr"), ["payload", "headers"], [
                   "oops"
                 ])
               ])
             else
               thread(id, [
                 mail("s_" <> id, at.(60), ~w(SENT), "Ping"),
                 mail("r_" <> id, at.(5), ~w(UNREAD), "Reply")
               ])
             end
           end}
        end)

    assert {:ok, cap_data, _} = Source.read("gmail", request(cap_routes), now)
    assert Agent.get(cap_counter, & &1) == 10
    assert cap_data[:source_lanes] == ["gmail_sent_replies"]
    assert length(cap_data["messages"]) == 9
    refute Enum.any?(cap_data["messages"], &(&1["threadId"] == "ok_11"))
  end

  test "Gmail sent-thread rescue fails closed on list/thread errors, halts chunked fetches on 429, and never masks unreadable inbox" do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    at = fn minutes -> now_ms - minutes * 60_000 end

    # 1) Malformed / failed messages.list (including explicit nextPageToken: null) leaves inbox readable and withholds :source_lanes.
    for bad_list <- [
          {:error, {:member_provider_http, 500}},
          {:ok, %{"messages" => "not-a-list"}},
          {:ok, %{"messages" => nil}},
          {:ok, %{"nextPageToken" => "tok"}},
          {:ok, %{"nextPageToken" => nil}},
          {:ok, %{"messages" => [], "nextPageToken" => nil}},
          {:ok, %{"messages" => [%{"id" => "m1"}]}}
        ] do
      routes = [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do: {:ok, %{"threads" => [%{"id" => "t_in"}]}},
             else: {:ok, %{}}
         end},
        {@gmail <> "/threads/t_in",
         thread("t_in", [mail("in1", at.(5), ~w(INBOX UNREAD), "Hi")])},
        {@gmail <> "/messages", bad_list}
      ]

      assert {:ok, %{"messages" => [%{"messageId" => "in1"}]} = data, _} =
               Source.read("gmail", request(routes), now)

      refute Map.has_key?(data, :source_lanes)
    end

    # 2) 12 intersected candidates: chunk 1 hits 429 -> chunk 2 is never requested (<=5 fetched),
    # all optional sent-reply calls disable retry, and lane is withheld.
    fetched = start_supervised!({Agent, fn -> 0 end})
    twelve = Enum.map(1..12, &"cand_#{&1}")

    routes_429 =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", {:ok, %{}}},
        {@gmail <> "/messages",
         fn q ->
           list_entries(
             q,
             Enum.map(twelve, &{"r_" <> &1, &1}),
             Enum.map(twelve, &{"s_" <> &1, &1})
           )
         end}
      ] ++
        Enum.map(twelve, fn id ->
          {@gmail <> "/threads/" <> id,
           fn _ ->
             Agent.update(fetched, &(&1 + 1))

             if id == "cand_2",
               do: {:error, {:member_provider_http, 429}},
               else:
                 thread(id, [
                   mail("s_" <> id, at.(60), ~w(SENT), "Ping"),
                   mail("r_" <> id, at.(5), ~w(UNREAD), "Reply")
                 ])
           end}
        end)

    check_retry_opt = fn url, opts ->
      if String.contains?(url, "/messages") or String.contains?(url, "/threads/cand_") do
        assert Keyword.get(opts, :retry) == false
      end
    end

    assert {:ok, data_429, _} = Source.read("gmail", request(routes_429, check_retry_opt), now)
    assert Agent.get(fetched, & &1) == 5
    refute Map.has_key?(data_429, :source_lanes)
    assert length(data_429["messages"]) == 4

    # 3) Mismatched thread ID, 404, failed inbox intersection, and stressed inbox all withhold :source_lanes.
    routes_mismatch = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads", {:ok, %{}}},
      {@gmail <> "/messages", {:ok, %{"messages" => [%{"id" => "m1", "threadId" => "t_exp"}]}}},
      {@gmail <> "/threads/t_exp",
       thread("t_other", [
         mail("s1", at.(60), ~w(SENT), "Ping"),
         mail("r1", at.(5), ~w(UNREAD), "Reply")
       ])}
    ]

    assert {:ok, %{"messages" => []} = data_mm, _} =
             Source.read("gmail", request(routes_mismatch), now)

    refute Map.has_key?(data_mm, :source_lanes)

    # Non-transient 404 keeps verified peer across chunks, but withholds :source_lanes.
    routes_404 = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads", {:ok, %{}}},
      {@gmail <> "/messages",
       fn q ->
         list_entries(
           q,
           [{"r_gone", "t_gone"}, {"rk", "t_keep"}],
           [{"s_gone", "t_gone"}, {"sk", "t_keep"}]
         )
       end},
      {@gmail <> "/threads/t_gone", {:error, {:member_provider_http, 404}}},
      {@gmail <> "/threads/t_keep",
       thread("t_keep", [
         mail("sk", at.(60), ~w(SENT), "Ping"),
         mail("rk", at.(5), ~w(UNREAD), "Kept reply")
       ])}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "rk"}]} = data_404, _} =
             Source.read("gmail", request(routes_404), now)

    refute Map.has_key?(data_404, :source_lanes)

    # Non-transient 404 in inbox does NOT trigger global halt: peer optional candidate is still fetched,
    # while the failed intersected thread is NOT re-fetched (per-ID count == 1) and lane is withheld.
    counts_404 = start_supervised!({Agent, fn -> %{} end}, id: :counts_inbox_404)
    bump_404 = fn id -> Agent.update(counts_404, &Map.update(&1, id, 1, fn n -> n + 1 end)) end

    routes_inbox_404 = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t_good"}, %{"id" => "t_bad"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t_good",
       fn _ ->
         bump_404.("t_good")
         thread("t_good", [mail("g1", at.(5), ~w(INBOX UNREAD), "Ok")])
       end},
      {@gmail <> "/threads/t_bad",
       fn _ ->
         bump_404.("t_bad")
         {:error, {:member_provider_http, 404}}
       end},
      {@gmail <> "/threads/t_other_opt",
       fn _ ->
         bump_404.("t_other_opt")

         thread("t_other_opt", [
           mail("so_1", at.(60), ~w(SENT), "Ping"),
           mail("opt1", at.(4), ~w(UNREAD Label_Work), "Optional reply")
         ])
       end},
      {@gmail <> "/messages",
       fn q ->
         list_entries(
           q,
           [{"rb", "t_bad"}, {"opt1", "t_other_opt"}],
           [{"sb", "t_bad"}, {"so_1", "t_other_opt"}]
         )
       end}
    ]

    assert {:ok, data_404_in, _} = Source.read("gmail", request(routes_inbox_404), now)
    assert Enum.sort(Enum.map(data_404_in["messages"], & &1["messageId"])) == ~w(g1 opt1)
    assert Agent.get(counts_404, & &1) == %{"t_good" => 1, "t_bad" => 1, "t_other_opt" => 1}
    refute Map.has_key?(data_404_in, :source_lanes)

    # Stressed inbox (429) skips optional thread fetches entirely and withholds lane.
    routes_inbox_fail = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t_good"}, %{"id" => "t_bad"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t_good",
       thread("t_good", [mail("g1", at.(5), ~w(INBOX UNREAD), "Ok")])},
      {@gmail <> "/threads/t_bad", {:error, {:member_provider_http, 429}}},
      {@gmail <> "/messages",
       fn q ->
         list_entries(
           q,
           [{"rb", "t_bad"}, {"opt1", "t_other_opt"}],
           [{"sb", "t_bad"}, {"so_1", "t_other_opt"}]
         )
       end}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "g1"}]} = data_if, _} =
             Source.read("gmail", request(routes_inbox_fail), now)

    refute Map.has_key?(data_if, :source_lanes)

    # 4) Unreadable inbox (404, non-empty terms, non-matching promo) is never masked by valid reused or uncached optional replies.
    promo_checked = start_supervised!({Agent, fn -> 0 end}, id: :promo_miss_checked)

    routes_all_bad = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         cond do
           String.contains?(q["q"], " category:promotions ") ->
             {:ok, %{"threads" => [%{"id" => "t_promo_miss"}]}}

           q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important") ->
             {:ok, %{"threads" => [%{"id" => "t_bad"}, %{"id" => "t_mixed"}]}}

           true ->
             {:ok, %{}}
         end
       end},
      {@gmail <> "/threads/t_bad", {:error, {:member_provider_http, 404}}},
      {@gmail <> "/threads/t_mixed",
       thread("t_mixed", [
         mail("mx1", at.(90), ~w(INBOX), "Initial"),
         mail("mx2", at.(60), ~w(SENT), "My reply"),
         mail("mx3", at.(5), ~w(UNREAD Label_Work), "Filtered reply")
       ])},
      {@gmail <> "/threads/t_promo_miss",
       fn _ ->
         Agent.update(promo_checked, &(&1 + 1))

         thread("t_promo_miss", [
           mail("pm1", at.(5), ~w(INBOX CATEGORY_PROMOTIONS), "Unrelated newsletter")
         ])
       end},
      {@gmail <> "/messages",
       fn q ->
         list_entries(
           q,
           [{"mx3", "t_mixed"}, {"ro", "t_opt"}],
           [{"mx2", "t_mixed"}, {"so", "t_opt"}]
         )
       end}
    ]

    assert {:error, :member_source_context_unavailable} =
             Source.read("gmail", request(routes_all_bad), now, targets: %{"terms" => ["Acme"]})

    assert Agent.get(promo_checked, & &1) == 1
  end

  test "Gmail advances inbox, promotions, and spam without waiting for stalled optional sent-reply lists" do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    at = fn minutes -> now_ms - minutes * 60_000 end
    test_pid = self()
    expired? = start_supervised!({Agent, fn -> false end}, id: :shared_deadline_expired)

    base_request =
      request([
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads",
         fn q ->
           cond do
             String.contains?(q["q"], " category:promotions ") ->
               {:ok, %{"threads" => [%{"id" => "t_promo"}]}}

             q["q"] =~ "in:spam" ->
               {:ok, %{"threads" => [%{"id" => "t_spam"}]}}

             q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important") ->
               {:ok, %{"threads" => [%{"id" => "t_bad"}]}}

             true ->
               {:ok, %{}}
           end
         end},
        {@gmail <> "/threads/t_bad", {:error, {:member_provider_http, 404}}},
        {@gmail <> "/threads/t_promo",
         fn _ ->
           send(test_pid, :promo_started)
           thread("t_promo", [mail("p1", at.(5), ~w(INBOX CATEGORY_PROMOTIONS), "Acme launch")])
         end},
        {@gmail <> "/threads/t_spam",
         fn _ ->
           send(test_pid, :spam_started)
           thread("t_spam", [mail("sp1", at.(5), ~w(SPAM), "Spam note")])
         end},
        {@gmail <> "/messages",
         fn q ->
           if q["q"] =~ "is:unread" do
             send(test_pid, {:unread_started, self()})

             SystemsRuntime.Proc.receive do
               :deadline_hit -> {:error, :member_read_deadline}
             end
           else
             {:ok, %{}}
           end
         end}
      ])

    timed_request = fn method, url, opts ->
      res =
        if Agent.get(expired?, & &1) do
          {:error, :member_read_deadline}
        else
          base_request.(method, url, opts)
        end

      if String.contains?(url, "/threads/t_spam"), do: send(test_pid, :spam_returned)
      res
    end

    reader =
      SystemsRuntime.Task.async(fn ->
        Source.read("gmail", timed_request, now, targets: %{"terms" => ["Acme"]})
      end)

    unread_pid =
      SystemsRuntime.Proc.receive do
        {:unread_started, pid} -> pid
      end

    for tag <- [:promo_started, :spam_started, :spam_returned] do
      SystemsRuntime.Proc.receive do
        ^tag -> :ok
      end
    end

    # Only after promo and spam have both completed does the stalled optional list hit the shared deadline.
    Agent.update(expired?, fn _ -> true end)
    send(unread_pid, :deadline_hit)

    assert {:ok, data, _} = SystemsRuntime.Task.await(reader, :infinity)
    assert Enum.sort(Enum.map(data["messages"], & &1["messageId"])) == ~w(p1 sp1)
    assert data[:source_warnings] == [:member_source_context_unavailable]
    refute Map.has_key?(data, :source_lanes)

    # When primary fails with no matching promo, the stalled optional list task is shut down immediately.
    fail_request =
      request([
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do: {:ok, %{"threads" => [%{"id" => "t_bad"}]}},
             else: {:ok, %{}}
         end},
        {@gmail <> "/threads/t_bad",
         fn _ ->
           send(test_pid, {:bad_started, self()})

           SystemsRuntime.Proc.receive do
             :release_bad -> {:error, {:member_provider_http, 404}}
           end
         end},
        {@gmail <> "/messages",
         fn q ->
           if q["q"] =~ "is:unread" do
             send(test_pid, {:fail_unread_started, self()})

             SystemsRuntime.Proc.receive do
               :never -> :ok
             end
           else
             {:ok, %{}}
           end
         end}
      ])

    fail_reader =
      SystemsRuntime.Task.async(fn ->
        Source.read("gmail", fail_request, now, targets: %{})
      end)

    fail_unread_pid =
      SystemsRuntime.Proc.receive do
        {:fail_unread_started, pid} -> pid
      end

    bad_pid =
      SystemsRuntime.Proc.receive do
        {:bad_started, pid} -> pid
      end

    mon_ref = Process.monitor(fail_unread_pid)
    send(bad_pid, :release_bad)

    assert {:error, :member_source_context_unavailable} =
             SystemsRuntime.Task.await(fail_reader, :infinity)

    SystemsRuntime.Proc.receive do
      {:DOWN, ^mon_ref, :process, ^fail_unread_pid, _reason} -> :ok
    end
  end

  test "Gmail evaluates full sent-reply intersection for failures and reuse before capping extra fetches at 10" do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    at = fn minutes -> now_ms - minutes * 60_000 end
    mixed_ids = Enum.map(1..10, &"mix_#{&1}")
    extra_ids = ~w(extra_1 extra_2)
    counts = start_supervised!({Agent, fn -> %{} end}, id: :reuse_cap_counts)
    bump = fn id -> Agent.update(counts, &Map.update(&1, id, 1, fn n -> n + 1 end)) end

    routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do: {:ok, %{"threads" => Enum.map(mixed_ids, &%{"id" => &1})}},
             else: {:ok, %{}}
         end},
        {@gmail <> "/messages",
         fn q ->
           all = mixed_ids ++ extra_ids
           list_entries(q, Enum.map(all, &{"r_" <> &1, &1}), Enum.map(all, &{"s_" <> &1, &1}))
         end}
      ] ++
        Enum.map(mixed_ids, fn id ->
          {@gmail <> "/threads/" <> id,
           fn _ ->
             bump.(id)

             thread(id, [
               mail("i_" <> id, at.(90), ~w(INBOX), "Init"),
               mail("s_" <> id, at.(60), ~w(SENT), "Sent"),
               mail("r_" <> id, at.(5), ~w(UNREAD Label_Work), "Reply")
             ])
           end}
        end) ++
        Enum.map(extra_ids, fn id ->
          {@gmail <> "/threads/" <> id,
           fn _ ->
             bump.(id)

             thread(id, [
               mail("s_" <> id, at.(60), ~w(SENT), "Sent"),
               mail("r_" <> id, at.(5), ~w(UNREAD Label_Work), "Extra reply")
             ])
           end}
        end)

    assert {:ok, data, _} = Source.read("gmail", request(routes), now)
    assert length(data["messages"]) == 12
    assert data[:source_lanes] == ["gmail_sent_replies"]
    recorded = Agent.get(counts, & &1)
    assert Enum.all?(mixed_ids ++ extra_ids, &(recorded[&1] == 1))

    # 11th intersected thread failed in inbox (404): still detected across the full intersection,
    # never re-fetched, and withholds :source_lanes.
    fail_counts = start_supervised!({Agent, fn -> %{} end}, id: :reuse_fail_counts)
    bump_fail = fn id -> Agent.update(fail_counts, &Map.update(&1, id, 1, fn n -> n + 1 end)) end

    routes_fail11 =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do:
               {:ok,
                %{
                  "threads" => Enum.map(["in_keep" | mixed_ids] ++ ["fail_11"], &%{"id" => &1})
                }},
             else: {:ok, %{}}
         end},
        {@gmail <> "/threads/in_keep",
         thread("in_keep", [mail("ik_1", at.(2), ~w(INBOX UNREAD), "Readable inbox")])},
        {@gmail <> "/messages",
         fn q ->
           all = mixed_ids ++ ["fail_11"]
           list_entries(q, Enum.map(all, &{"r_" <> &1, &1}), Enum.map(all, &{"s_" <> &1, &1}))
         end},
        {@gmail <> "/threads/fail_11",
         fn _ ->
           bump_fail.("fail_11")
           {:error, {:member_provider_http, 404}}
         end}
      ] ++
        Enum.map(mixed_ids, fn id ->
          {@gmail <> "/threads/" <> id,
           fn _ ->
             bump_fail.(id)

             thread(id, [
               mail("i_" <> id, at.(90), ~w(INBOX), "Init"),
               mail("s_" <> id, at.(60), ~w(SENT), "Sent"),
               mail("r_" <> id, at.(5), ~w(UNREAD Label_Work), "Reply")
             ])
           end}
        end)

    assert {:ok, data_fail11, _} = Source.read("gmail", request(routes_fail11), now)
    assert length(data_fail11["messages"]) == 11
    assert Agent.get(fail_counts, & &1)["fail_11"] == 1
    refute Map.has_key?(data_fail11, :source_lanes)
  end

  test "Gmail caches failed threads across inbox/promo/spam monotonically and isolates optional task exits" do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    at = fn minutes -> now_ms - minutes * 60_000 end
    counts = start_supervised!({Agent, fn -> %{} end}, id: :overlap_fail_counts)

    bump = fn id ->
      Agent.get_and_update(counts, fn map ->
        next = Map.get(map, id, 0) + 1
        {next, Map.put(map, id, next)}
      end)
    end

    # 1) t_overlap matches inbox, promo, spam, and both message lists; 1st call returns 404,
    # 2nd would succeed. Primary must fetch it only once, keep failure monotonic, and withhold :source_lanes.
    overlap_routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         cond do
           String.contains?(q["q"], " category:promotions ") ->
             {:ok, %{"threads" => [%{"id" => "t_overlap"}]}}

           q["q"] =~ "in:spam" ->
             {:ok, %{"threads" => [%{"id" => "t_overlap"}]}}

           q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important") ->
             {:ok, %{"threads" => [%{"id" => "t_good"}, %{"id" => "t_overlap"}]}}

           true ->
             {:ok, %{}}
         end
       end},
      {@gmail <> "/threads/t_good",
       thread("t_good", [mail("g1", at.(2), ~w(INBOX UNREAD), "Healthy inbox")])},
      {@gmail <> "/threads/t_overlap",
       fn _ ->
         if bump.("t_overlap") == 1 do
           {:error, {:member_provider_http, 404}}
         else
           thread("t_overlap", [
             mail("ov_s", at.(60), ~w(SENT), "Ping"),
             mail("ov_r", at.(5), ~w(UNREAD Label_Work), "Acme reply on retry")
           ])
         end
       end},
      {@gmail <> "/messages",
       fn q -> list_entries(q, [{"ov_r", "t_overlap"}], [{"ov_s", "t_overlap"}]) end}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "g1"}]} = ov_data, _} =
             Source.read("gmail", request(overlap_routes), now, targets: %{"terms" => ["Acme"]})

    assert Agent.get(counts, & &1)["t_overlap"] == 1
    refute Map.has_key?(ov_data, :source_lanes)

    # 2) Abnormal exit inside optional messages.list task never crashes the primary inbox read.
    list_exit_routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t_good"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t_good",
       thread("t_good", [mail("g2", at.(2), ~w(INBOX UNREAD), "Primary survives")])},
      {@gmail <> "/messages",
       fn q ->
         if q["q"] =~ "is:unread", do: exit(:boom_optional_list), else: {:ok, %{}}
       end}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "g2"}]} = le_data, _} =
             Source.read("gmail", request(list_exit_routes), now)

    refute Map.has_key?(le_data, :source_lanes)

    # 3) Abnormal exit inside optional chunked threads.get preserves primary/peers, halts chunk 2, and withholds lane.
    Agent.update(counts, fn _ -> %{} end)
    twelve = Enum.map(1..12, &"ex_#{&1}")

    thread_exit_routes =
      [
        {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
        {@gmail <> "/threads", {:ok, %{}}},
        {@gmail <> "/messages",
         fn q ->
           list_entries(
             q,
             Enum.map(twelve, &{"r_" <> &1, &1}),
             Enum.map(twelve, &{"s_" <> &1, &1})
           )
         end}
      ] ++
        Enum.map(twelve, fn id ->
          {@gmail <> "/threads/" <> id,
           fn _ ->
             bump.(id)

             if id == "ex_2" do
               exit(:boom_optional_thread)
             else
               thread(id, [
                 mail("s_" <> id, at.(60), ~w(SENT), "Ping"),
                 mail("r_" <> id, at.(5), ~w(UNREAD), "Reply")
               ])
             end
           end}
        end)

    assert {:ok, te_data, _} = Source.read("gmail", request(thread_exit_routes), now)
    assert map_size(Agent.get(counts, & &1)) == 5
    assert length(te_data["messages"]) == 4
    refute Map.has_key?(te_data, :source_lanes)

    # 4) Mismatched thread.id returned for A is normalized to error before caching/parsing,
    # so promo/inbox never emit wrong payload B and A is fetched only once with lane withheld.
    Agent.update(counts, fn _ -> %{} end)

    mismatch_primary_routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         cond do
           String.contains?(q["q"], " category:promotions ") ->
             {:ok, %{"threads" => [%{"id" => "t_req_a"}]}}

           q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important") ->
             {:ok, %{"threads" => [%{"id" => "t_good"}, %{"id" => "t_req_a"}]}}

           true ->
             {:ok, %{}}
         end
       end},
      {@gmail <> "/threads/t_good",
       thread("t_good", [mail("g3", at.(2), ~w(INBOX UNREAD), "Healthy")])},
      {@gmail <> "/threads/t_req_a",
       fn _ ->
         bump.("t_req_a")

         thread("t_resp_b", [
           mail("b1", at.(5), ~w(INBOX CATEGORY_PROMOTIONS), "Acme wrong payload")
         ])
       end},
      {@gmail <> "/messages",
       fn q -> list_entries(q, [{"b1", "t_req_a"}], [{"s_a", "t_req_a"}]) end}
    ]

    assert {:ok, %{"messages" => [%{"messageId" => "g3"}]} = mm_data, _} =
             Source.read("gmail", request(mismatch_primary_routes), now,
               targets: %{"terms" => ["Acme"]}
             )

    assert Agent.get(counts, & &1)["t_req_a"] == 1
    refute Map.has_key?(mm_data, :source_lanes)

    # 5) Killing the parent reader process immediately terminates blocked optional worker processes.
    test_pid = self()

    kill_parent_routes = [
      {@gmail <> "/profile", {:ok, %{"emailAddress" => "member@example.com"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t_hold"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t_hold",
       fn _ ->
         SystemsRuntime.Proc.receive do
           :never -> :ok
         end
       end},
      {@gmail <> "/messages",
       fn q ->
         if q["q"] =~ "is:unread" do
           send(test_pid, {:opt_worker_pid, self()})

           SystemsRuntime.Proc.receive do
             :never -> :ok
           end
         else
           {:ok, %{}}
         end
       end}
    ]

    {reader_pid, reader_ref} =
      SystemsRuntime.Proc.spawn_monitor(fn ->
        Source.read("gmail", request(kill_parent_routes), now)
      end)

    worker_pid =
      SystemsRuntime.Proc.receive do
        {:opt_worker_pid, pid} -> pid
      end

    worker_ref = Process.monitor(worker_pid)
    Process.exit(reader_pid, :kill)

    SystemsRuntime.Proc.receive do
      {:DOWN, ^reader_ref, :process, ^reader_pid, :killed} -> :ok
    end

    SystemsRuntime.Proc.receive do
      {:DOWN, ^worker_ref, :process, ^worker_pid, _reason} -> :ok
    end
  end

  test "Gmail historyId incremental sync, fallbacks, and partial 429 cursor freeze" do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    at = fn minutes -> now_ms - minutes * 60_000 end

    # 1. Full read records :source_sync_cursor when clean, and omits it when a thread hits 429.
    clean_full_routes = [
      {@gmail <> "/profile",
       {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1000"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t1"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t1",
       thread("t1", [mail("m1", at.(10), ~w(INBOX UNREAD), "First mail")])},
      {@gmail <> "/messages", {:ok, %{}}}
    ]

    assert {:ok, full_data, _} = Source.read("gmail", request(clean_full_routes), now)

    assert full_data[:source_sync_cursor] == %{
             "gmailHistoryId" => "1000",
             "mailbox" => "member@example.com",
             "fullSyncAt" => now_ms
           }

    partial_429_full_routes = [
      {@gmail <> "/profile",
       {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1005"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t1"}, %{"id" => "t2"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t1",
       thread("t1", [mail("m1", at.(10), ~w(INBOX UNREAD), "First mail")])},
      {@gmail <> "/threads/t2", {:error, {:member_provider_http, 429, 3_000}}},
      {@gmail <> "/messages", {:ok, %{}}}
    ]

    assert {:ok, partial_full_data, _} =
             Source.read("gmail", request(partial_429_full_routes), now)

    refute Map.has_key?(partial_full_data, :source_sync_cursor)

    cursor = %{
      "gmailHistoryId" => "1000",
      "mailbox" => "member@example.com",
      "fullSyncAt" => now_ms - 5 * 60_000
    }

    # 2. Incremental empty history: exactly 2 Gmail API calls, advances historyId.
    empty_calls = start_supervised!({Agent, fn -> 0 end}, id: :inc_empty_calls)

    empty_req = fn method, url, opts ->
      Agent.update(empty_calls, &(&1 + 1))

      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1020"}}},
        {@gmail <> "/history", {:ok, %{"historyId" => "1020"}}}
      ]).(method, url, opts)
    end

    assert {:ok, empty_data, _} = Source.read("gmail", empty_req, now, sync_cursor: cursor)
    assert Agent.get(empty_calls, & &1) == 2
    assert empty_data["messages"] == []
    assert empty_data[:source_incremental] == true
    assert empty_data[:source_removed_thread_ids] == []
    assert empty_data[:source_sync_cursor]["gmailHistoryId"] == "1020"

    # 3. Incremental 1 new message: exactly 3 Gmail API calls.
    new_calls = start_supervised!({Agent, fn -> 0 end}, id: :inc_new_calls)

    new_req = fn method, url, opts ->
      Agent.update(new_calls, &(&1 + 1))

      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1030"}}},
        {@gmail <> "/history",
         {:ok,
          %{
            "historyId" => "1030",
            "history" => [
              %{"messagesAdded" => [%{"message" => %{"id" => "m2", "threadId" => "t_new"}}]}
            ]
          }}},
        {@gmail <> "/threads/t_new",
         thread("t_new", [mail("m2", at.(1), ~w(INBOX UNREAD), "New arrival")])}
      ]).(method, url, opts)
    end

    assert {:ok, inc_new, _} = Source.read("gmail", new_req, now, sync_cursor: cursor)
    assert Agent.get(new_calls, & &1) == 3
    assert inc_new[:source_incremental] == true
    assert Enum.map(inc_new["messages"], & &1["messageId"]) == ["m2"]
    assert inc_new[:source_removed_thread_ids] == []
    assert inc_new[:source_sync_cursor]["gmailHistoryId"] == "1030"

    # 4. Incremental archived/replied thread and 404 deleted thread appear in :source_removed_thread_ids.
    removed_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1040"}}},
        {@gmail <> "/history",
         {:ok,
          %{
            "historyId" => "1040",
            "history" => [
              %{
                "labelsRemoved" => [%{"message" => %{"id" => "m1", "threadId" => "t_archived"}}],
                "messagesDeleted" => [%{"message" => %{"id" => "m9", "threadId" => "t_deleted"}}]
              }
            ]
          }}},
        {@gmail <> "/threads/t_archived",
         thread("t_archived", [mail("m1", at.(10), ~w(SENT), "Replied and archived")])},
        {@gmail <> "/threads/t_deleted", {:error, {:member_provider_http, 404}}}
      ])

    assert {:ok, inc_rem, _} = Source.read("gmail", removed_req, now, sync_cursor: cursor)
    assert inc_rem["messages"] == []
    assert Enum.sort(inc_rem[:source_removed_thread_ids]) == ["t_archived", "t_deleted"]
    assert inc_rem[:source_sync_cursor]["gmailHistoryId"] == "1040"

    # 5. Incremental affected thread 429: keeps readable sibling, warns, and DOES NOT advance historyId.
    partial_inc_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1050"}}},
        {@gmail <> "/history",
         {:ok,
          %{
            "historyId" => "1050",
            "history" => [
              %{
                "messagesAdded" => [
                  %{"message" => %{"id" => "m_ok", "threadId" => "t_ok"}},
                  %{"message" => %{"id" => "m_429", "threadId" => "t_429"}}
                ]
              }
            ]
          }}},
        {@gmail <> "/threads/t_ok",
         thread("t_ok", [mail("m_ok", at.(1), ~w(INBOX UNREAD), "Readable")])},
        {@gmail <> "/threads/t_429", {:error, {:member_provider_http, 429, 5_000}}}
      ])

    assert {:ok, inc_partial, _} = Source.read("gmail", partial_inc_req, now, sync_cursor: cursor)
    assert Enum.map(inc_partial["messages"], & &1["messageId"]) == ["m_ok"]
    assert inc_partial[:source_warnings] == [{:member_provider_http, 429, 5_000}]
    assert inc_partial[:source_sync_cursor]["gmailHistoryId"] == "1000"

    # 6. history.list 404 -> falls back to full sync.
    fallback_404_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "2000"}}},
        {@gmail <> "/history", {:error, {:member_provider_http, 404}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do: {:ok, %{"threads" => [%{"id" => "t_full"}]}},
             else: {:ok, %{}}
         end},
        {@gmail <> "/threads/t_full",
         thread("t_full", [mail("m_full", at.(5), ~w(INBOX UNREAD), "Full fallback")])},
        {@gmail <> "/messages", {:ok, %{}}}
      ])

    assert {:ok, fb_404, _} = Source.read("gmail", fallback_404_req, now, sync_cursor: cursor)
    refute fb_404[:source_incremental] == true
    assert Enum.map(fb_404["messages"], & &1["messageId"]) == ["m_full"]
    assert fb_404[:source_sync_cursor]["gmailHistoryId"] == "2000"
    assert fb_404[:source_sync_cursor]["fullSyncAt"] == now_ms

    # 7. history.list 429 -> NEVER falls back to full sync; returns error directly.
    threads_called = start_supervised!({Agent, fn -> false end}, id: :inc_429_no_fallback)

    req_429 = fn method, url, opts ->
      if String.contains?(url, "/threads"), do: Agent.update(threads_called, fn _ -> true end)

      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1060"}}},
        {@gmail <> "/history", {:error, {:member_provider_http, 429, 8_000}}}
      ]).(method, url, opts)
    end

    assert {:error, {:member_provider_http, 429, 8_000}} =
             Source.read("gmail", req_429, now, sync_cursor: cursor)

    refute Agent.get(threads_called, & &1)

    # 8. > 60 minutes since fullSyncAt -> automatically runs full sync.
    stale_cursor = %{cursor | "fullSyncAt" => now_ms - 61 * 60_000}

    assert {:ok, stale_res, _} =
             Source.read("gmail", request(clean_full_routes), now, sync_cursor: stale_cursor)

    refute stale_res[:source_incremental] == true

    # 9. Mailbox changed -> automatically falls back to full sync.
    changed_mb_cursor = %{cursor | "mailbox" => "other@example.com"}

    assert {:ok, mb_res, _} =
             Source.read("gmail", request(clean_full_routes), now, sync_cursor: changed_mb_cursor)

    refute mb_res[:source_incremental] == true
    assert mb_res[:source_sync_cursor]["mailbox"] == "member@example.com"

    # 10. > 20 unique affected threads -> automatically falls back to full sync.
    many_entries =
      for i <- 1..21 do
        %{"messagesAdded" => [%{"message" => %{"id" => "m_#{i}", "threadId" => "t_#{i}"}}]}
      end

    many_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "3000"}}},
        {@gmail <> "/history", {:ok, %{"historyId" => "3000", "history" => many_entries}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do: {:ok, %{"threads" => [%{"id" => "t_full"}]}},
             else: {:ok, %{}}
         end},
        {@gmail <> "/threads/t_full",
         thread("t_full", [mail("m_full", at.(5), ~w(INBOX UNREAD), "Full fallback")])},
        {@gmail <> "/messages", {:ok, %{}}}
      ])

    assert {:ok, many_res, _} = Source.read("gmail", many_req, now, sync_cursor: cursor)
    refute many_res[:source_incremental] == true
    assert many_res[:source_sync_cursor]["gmailHistoryId"] == "3000"

    # 11. 10-day-old relabeled INBOX email is excluded by 7-day window and placed in :source_removed_thread_ids.
    old_10d_ms = now_ms - 10 * 86_400 * 1_000

    old_label_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1070"}}},
        {@gmail <> "/history",
         {:ok,
          %{
            "historyId" => "1070",
            "history" => [
              %{"labelsAdded" => [%{"message" => %{"id" => "m_old", "threadId" => "t_old_10d"}}]}
            ]
          }}},
        {@gmail <> "/threads/t_old_10d",
         thread("t_old_10d", [mail("m_old", old_10d_ms, ~w(INBOX UNREAD), "Ancient mail")])}
      ])

    assert {:ok, old_res, _} = Source.read("gmail", old_label_req, now, sync_cursor: cursor)
    assert old_res["messages"] == []
    assert old_res[:source_removed_thread_ids] == ["t_old_10d"]

    # 12. Multi-page history.list preserves first page's historyId ("1100"), not page 2's ("1150").
    multipage_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1150"}}},
        {@gmail <> "/history",
         fn q ->
           if q["pageToken"] == "p2" do
             {:ok,
              %{
                "historyId" => "1150",
                "history" => [
                  %{"messagesAdded" => [%{"message" => %{"id" => "mp2", "threadId" => "t_p2"}}]}
                ]
              }}
           else
             {:ok,
              %{
                "historyId" => "1100",
                "nextPageToken" => "p2",
                "history" => [
                  %{"messagesAdded" => [%{"message" => %{"id" => "mp1", "threadId" => "t_p1"}}]}
                ]
              }}
           end
         end},
        {@gmail <> "/threads/t_p1",
         thread("t_p1", [mail("mp1", at.(2), ~w(INBOX UNREAD), "Page 1")])},
        {@gmail <> "/threads/t_p2",
         thread("t_p2", [mail("mp2", at.(1), ~w(INBOX UNREAD), "Page 2")])}
      ])

    assert {:ok, mp_res, _} = Source.read("gmail", multipage_req, now, sync_cursor: cursor)
    assert Enum.map(mp_res["messages"], & &1["messageId"]) == ["mp1", "mp2"]
    assert mp_res[:source_sync_cursor]["gmailHistoryId"] == "1100"

    # 13. Full read with non-transient missing > 0 (e.g. 404 on one thread) omits :source_sync_cursor.
    missing_404_full_routes = [
      {@gmail <> "/profile",
       {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1090"}}},
      {@gmail <> "/threads",
       fn q ->
         if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
           do: {:ok, %{"threads" => [%{"id" => "t1"}, %{"id" => "t_404"}]}},
           else: {:ok, %{}}
       end},
      {@gmail <> "/threads/t1",
       thread("t1", [mail("m1", at.(10), ~w(INBOX UNREAD), "First mail")])},
      {@gmail <> "/threads/t_404", {:error, {:member_provider_http, 404}}},
      {@gmail <> "/messages", {:ok, %{}}}
    ]

    assert {:ok, missing_full_data, _} =
             Source.read("gmail", request(missing_404_full_routes), now)

    refute Map.has_key?(missing_full_data, :source_sync_cursor)

    # 14. Composio :not_found on thread fetch is NOT treated as Gmail deletion: freezes cursor and warns.
    composio_404_req =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1095"}}},
        {@gmail <> "/history",
         {:ok,
          %{
            "historyId" => "1095",
            "history" => [
              %{"messagesAdded" => [%{"message" => %{"id" => "m_nf", "threadId" => "t_nf"}}]}
            ]
          }}},
        {@gmail <> "/threads/t_nf", {:error, :not_found}}
      ])

    assert {:ok, nf_res, _} = Source.read("gmail", composio_404_req, now, sync_cursor: cursor)
    assert nf_res[:source_removed_thread_ids] == []
    assert nf_res[:source_sync_cursor]["gmailHistoryId"] == "1000"
    assert nf_res[:source_warnings] == [:member_source_context_unavailable]

    # 15. history.list non-transient non-auth error (e.g. 400) falls back to full sync.
    bad_req_400 =
      request([
        {@gmail <> "/profile",
         {:ok, %{"emailAddress" => "member@example.com", "historyId" => "1098"}}},
        {@gmail <> "/history", {:error, {:member_provider_http, 400}}},
        {@gmail <> "/threads",
         fn q ->
           if q["q"] =~ "in:inbox" and not (q["q"] =~ "is:important"),
             do: {:ok, %{"threads" => [%{"id" => "t1"}]}},
             else: {:ok, %{}}
         end},
        {@gmail <> "/threads/t1",
         thread("t1", [mail("m1", at.(10), ~w(INBOX UNREAD), "First mail")])},
        {@gmail <> "/messages", {:ok, %{}}}
      ])

    assert {:ok, fb_400, _} = Source.read("gmail", bad_req_400, now, sync_cursor: cursor)
    refute fb_400[:source_incremental] == true
    assert fb_400[:source_sync_cursor]["gmailHistoryId"] == "1098"

    # 16. Trailing newline in gmailHistoryId is rejected and falls back to full sync cleanly.
    newline_cursor = %{cursor | "gmailHistoryId" => "1000\n"}

    assert {:ok, nl_res, _} =
             Source.read("gmail", request(clean_full_routes), now, sync_cursor: newline_cursor)

    refute nl_res[:source_incremental] == true
    assert nl_res[:source_sync_cursor]["gmailHistoryId"] == "1000"

    # 17. /profile error during incremental read propagates verbatim (never :fallback_full).
    for profile_err <- [{:error, :not_found}, {:error, {:member_provider_http, 400}}] do
      assert ^profile_err =
               Source.read(
                 "gmail",
                 request([{@gmail <> "/profile", profile_err}]),
                 now,
                 sync_cursor: cursor
               )
    end
  end
end
