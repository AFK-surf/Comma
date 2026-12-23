defmodule CommaWeb.LocalRecommendationFlowSupport do
  @moduledoc false

  require SystemsRuntime.Proc

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Comma.WorkspaceTestSupport, only: [create_ready_workspace!: 1]
  use Oban.Testing, repo: Comma.Repo
  import Plug.Conn
  import Plug.Test
  alias Comma.Recommendations
  alias CommaWeb.RecommendationRuntime

  defmodule DraftLLM do
    use Agent

    def start_link(owner),
      do:
        Agent.start_link(
          fn ->
            %{
              owner: owner,
              mode: :normal,
              brief_mode: :normal,
              requests: [],
              brief_requests: [],
              archives: []
            }
          end,
          name: __MODULE__
        )

    def mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :mode, mode))
    def brief_mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :brief_mode, mode))
    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))
    def brief_requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.brief_requests))
    def archives, do: Agent.get(__MODULE__, & &1.archives)

    def record(fact),
      do: Agent.update(__MODULE__, &Map.update!(&1, :archives, fn all -> [fact | all] end))

    # A published briefing wakes the Router, whose turn reaches this model too,
    # as an encoded provider request, whenever it gets to run. Only Comma's own
    # model calls (message lists) are recorded, so `requests/0` does not depend
    # on whether that turn ran before the test reads it.
    def complete_stream(
          messages,
          tools,
          _delta,
          %{"entrypoint" => "comma_recommendation_briefs"} = opts
        ) do
      state =
        Agent.get_and_update(__MODULE__, fn state ->
          {state, %{state | brief_requests: [{messages, tools, opts} | state.brief_requests]}}
        end)

      case state.brief_mode do
        :failed ->
          {:error, %{"category" => "transport"}}

        brief_mode ->
          input = Jason.decode!(List.last(messages).content)
          items = input["items"] || []

          briefs =
            Enum.map(items, fn item ->
              merged_pre_merge_review? =
                brief_mode == :respect_linked and
                  String.contains?(item["title"] || "", "before merge") and
                  Enum.any?(item["linked"] || [], &(&1["merged"] == true))

              if (brief_mode == :suppress_fyi and String.contains?(item["title"] || "", "FYI")) or
                   merged_pre_merge_review? do
                %{"id" => item["id"], "decisionNeeded" => false, "options" => []}
              else
                %{
                  "id" => item["id"],
                  "decisionNeeded" => true,
                  "understanding" => "Decide on " <> (item["title"] || item["id"]),
                  "options" => [
                    %{
                      "label" => "Reply now",
                      "effect" => "reply",
                      "draft" => "Sounds good on " <> (item["title"] || item["id"])
                    }
                  ]
                }
              end
            end)

          {:final, Jason.encode!(%{"briefs" => briefs})}
      end
    end

    def complete_stream(messages, tools, _delta, opts) do
      state =
        Agent.get_and_update(__MODULE__, fn state ->
          if is_list(messages),
            do: {state, %{state | requests: [{messages, tools, opts} | state.requests]}},
            else: {state, state}
        end)

      if state.mode == :hold do
        SystemsRuntime.Proc.send(state.owner, {:model_waiting, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :continue -> :ok
        end
      end

      case state.mode do
        :deepseek_chat ->
          transport = fn _url, request ->
            body = Jason.decode!(request[:body])
            SystemsRuntime.Proc.send(state.owner, {:routine_provider_request, body})

            {status, payload} =
              if get_in(body, ["response_format", "type"]) in [nil, "text", "json_object"] do
                delta = %{
                  "choices" => [%{"delta" => %{"content" => Jason.encode!(draft(messages))}}]
                }

                {200, "data: " <> Jason.encode!(delta) <> "\n\ndata: [DONE]\n\n"}
              else
                {400, Jason.encode!(%{"error" => %{"message" => "Unsupported response_format"}})}
              end

            {:cont, {_, response}} =
              request[:into].({:data, payload}, {Req.new(), Req.Response.new(status: status)})

            {:ok, response}
          end

          SalixLlm.OpenAIChat.complete_stream(
            messages,
            tools,
            fn _ -> :ok end,
            Map.put(opts, "transport", transport)
          )

        :reordered ->
          {:final, Jason.encode!(Map.update!(draft(messages), "selected", &Enum.reverse/1))}

        :malformed_rows ->
          [first | rest] = draft(messages)["selected"]

          rows =
            [first, %{"id" => "unknown", "recommendation" => "Review unknown work"}] ++
              [%{first | "recommendation" => "Review it again"}] ++
              Enum.map(rest, fn row ->
                if row["recommendation"] == "Review Second",
                  do: %{row | "recommendation" => "Review https://example.com/second"},
                  else: row
              end)

          {:final, Jason.encode!(%{"selected" => rows})}

        :unknown_rows ->
          {:final,
           Jason.encode!(%{
             "selected" => [%{"id" => "unknown", "recommendation" => "Review unknown work"}]
           })}

        :invalid ->
          {:final, "not JSON"}

        # MiniMax writes its reasoning into the answer before the object.
        :thinking ->
          {:final, "<think>Rank the work.</think>\n\n" <> Jason.encode!(draft(messages))}

        :fenced ->
          {:final, "```json\n" <> Jason.encode!(draft(messages)) <> "\n```"}

        :failed ->
          {:error, %{"category" => "transport"}}

        :failed_judgment ->
          {:error, %{"category" => "permanent_provider_error", "retryable" => false}}

        {:custom, fun} when is_function(fun, 2) ->
          fun.(messages, opts)

        {:error_meta, meta} ->
          {:error, meta}

        :unrelated ->
          input = Jason.decode!(List.last(messages).content)
          candidate = hd(input["candidates"])

          parts = [
            %{"text" => "Organize a birthday party using "},
            %{"reference" => candidate["id"], "label" => "PAY-1"}
          ]

          {:final,
           Jason.encode!(%{
             "title" => "Your work",
             "paragraphs" => [parts],
             "routines" => [
               %{
                 "source" => candidate["source"],
                 "layout" => "text",
                 "items" => [
                   %{
                     "parts" => parts,
                     "action" => %{
                       "type" => "open_task_form",
                       "label" => "Plan party",
                       "prompt" => "Organize a birthday party"
                     }
                   }
                 ]
               }
             ]
           })}

        _ ->
          case draft(messages) do
            # Like a model whose output runs past its limit on one input.
            :output_limit ->
              {:error,
               %{
                 "category" => "permanent_provider_error",
                 "reason" => "output_token_limit",
                 "retryable" => false
               }}

            answer ->
              {:final, Jason.encode!(answer)}
          end
      end
    end

    # The Router's judgment: work items become suggestions, "No work" is omitted.
    # The screening interrupts for an approval due today and a review request
    # without a deadline.
    defp draft(messages) do
      input =
        messages
        |> Enum.filter(&(&1.role == "user"))
        |> Enum.reduce(%{}, fn %{content: content}, acc ->
          Map.merge(acc, Jason.decode!(content))
        end)

      cond do
        Map.has_key?(input, "people") -> glossary(input)
        Map.has_key?(input["contentSchema"]["properties"], "entries") -> portrait(input)
        Map.has_key?(input["contentSchema"]["properties"], "threads") -> open_threads(input)
        Map.has_key?(input["contentSchema"]["properties"], "items") -> open_threads_check(input)
        Map.has_key?(input["contentSchema"]["properties"], "decision") -> attention(input)
        true -> member_or_generic(input)
      end
    end

    # The owner's correction in each meeting Task the input has, and one from
    # a Task it lacks; a name the notes about people show, a name nobody wrote,
    # a name the Router's lines already hold and a word of the recording
    # instruction Comma sends.
    defp open_threads_check(%{"items" => items}) when is_list(items) do
      %{
        "items" =>
          Enum.map(items, fn item ->
            merged? =
              Enum.any?(item["linked"] || [], &(&1["merged"] == true or &1["state"] == "closed"))

            post_merge? =
              String.contains?(item["summary"] || "", "After") or
                String.contains?(item["quote"] || "", "after")

            %{"id" => item["id"], "open" => not (merged? and not post_merge?)}
          end)
      }
    end

    defp glossary(input) do
      %{
        "corrections" =>
          [%{"task" => "cnv1_unknown", "heard" => "鹤洋", "right" => "Heyang Zhou"}] ++
            for(
              task <- input["tasks"],
              do: %{"task" => task["task"], "heard" => "赫洋", "right" => "Heyang"}
            ),
        "names" => [
          %{"right" => "Heyang Zhou"},
          %{"right" => "Invented Person"},
          %{"right" => "zanwei"},
          %{"right" => "Copilot"}
        ]
      }
    end

    # The portrait cites the member's first own message; an entry with made-up
    # evidence must not survive.
    defp portrait(input) do
      own_entries =
        case input["ownMessages"] do
          [own | _] ->
            [
              %{
                "kind" => "duty",
                "text" => "renews the patrol token",
                "evidence" => [own["permalink"]]
              },
              %{
                "kind" => "duty",
                "text" => "approves payroll",
                "evidence" => ["https://example.com/x"]
              }
            ]

          _ ->
            []
        end

      interest_entries =
        case input["personalSignals"] do
          [signal | _] ->
            [
              %{
                "kind" => "interest",
                "text" => "follows Steam indie wishlist discounts",
                "evidence" => [signal["url"]],
                "watch" => ["term:Steam", "term:Hollow Knight", "term:sale"]
              }
            ]

          _ ->
            []
        end

      %{"entries" => own_entries ++ interest_entries}
    end

    # The first own message is a promise; a thread citing a made-up permalink
    # must not survive.
    defp open_threads(input) do
      [own | _] = input["ownMessages"]

      thread = fn summary, evidence ->
        %{
          "kind" => "promised",
          "status" => "open",
          "summary" => summary,
          "counterpart" => "Milo",
          "due" => nil,
          "evidence" => evidence
        }
      end

      %{
        "threads" => [
          thread.("Send Milo the patrol report", [own["permalink"]]),
          thread.("Approve payroll", ["https://example.com/x"])
        ]
      }
    end

    defp attention(input) do
      if Enum.any?(input["candidates"], &(&1["excerpt"] =~ "never ends")) do
        :output_limit
      else
        rated =
          Enum.map(input["candidates"], fn candidate ->
            cond do
              # A notice that names no request: the evidence cannot tell
              # whether the member must act, and the model names it first.
              candidate["excerpt"] =~ "status changed" ->
                {"unclear", candidate}

              # A GitHub notification with only its reason: like the real
              # model, the judge cannot tell whether the member must act.
              (get_in(candidate, ["context", "text"]) || "") =~ "reason: author" and
                  not ((get_in(candidate, ["context", "text"]) || "") =~ "state:") ->
                {"unclear", candidate}

              # A deletion notice: the judge needs the deadline, which only
              # the full text holds.
              candidate["excerpt"] =~ "Account notice" ->
                if (get_in(candidate, ["context", "text"]) || "") =~ "permanently deleted",
                  do: {"critical", candidate},
                  else: {"unclear", candidate}

              # An error report whose details are in its attached file: like
              # the real model, the judge sees a user's product failing only
              # when the attachment was read.
              candidate["excerpt"] =~ "Error report" ->
                if (get_in(candidate, ["context", "text"]) || "") =~ "ScreenCam 1.0.15",
                  do: {"high", candidate},
                  else: {"normal", candidate}

              candidate["excerpt"] =~ "already resolved" ->
                {"resolved", candidate}

              candidate["excerpt"] =~ "verification code" ->
                {"critical", candidate}

              candidate["excerpt"] =~ ~r/approve|Invitation/ or
                  (get_in(candidate, ["context", "text"]) || "") =~ "approval tomorrow" ->
                {"critical", candidate}

              candidate["excerpt"] =~ "review" ->
                {"high", candidate}

              candidate["excerpt"] =~ ~r/assigned to you|teammate's pull request #13/ ->
                {"normal", candidate}

              true ->
                {"low", candidate}
            end
          end)

        # One matter per screening: the level the judge would have given it
        # becomes its decision.
        [{level, candidate}] = rated

        # A reminder only repeats the newest earlier matter; a moved
        # deadline is a new step of it.
        continues =
          if candidate["excerpt"] =~ ~r/Reminder:|moved|Following up/,
            do: get_in(input, ["matters", Access.at(0), "id"])

        Map.merge(
          %{
            "id" => candidate["id"],
            "continues" => continues,
            "repeats" => candidate["excerpt"] =~ "Reminder:",
            "code" => candidate["excerpt"] =~ "verification code",
            "role" => role(candidate),
            "link" => link(candidate),
            "decision" => decision(level),
            "reason" => "From the evidence.",
            "message" =>
              if(candidate["excerpt"] =~ "verification code",
                do: candidate["excerpt"],
                else:
                  "Milo is waiting for your launch approval today. Want me to draft the reply?"
              ),
            "cost" => "",
            "due" => nil,
            "reversible" => true
          },
          cost(candidate, level, input["currentTime"])
        )
      end
    end

    defp decision("unclear"), do: "unclear"
    defp decision("resolved"), do: "resolved"
    defp decision(level) when level in ~w(critical high), do: "interrupt"
    defp decision(_level), do: "briefing"

    # Another person's pull request the member can see, or a review someone
    # else took up, is not the member's move.
    defp role(candidate) do
      text = (candidate["excerpt"] || "") <> " " <> (get_in(candidate, ["context", "text"]) || "")

      cond do
        # An accepted meeting needs nothing until the day comes near.
        text =~ "Invitation" -> if(text =~ "starts soon", do: "act", else: "calendar")
        text =~ "is reviewing it" -> "waiting"
        true -> "act"
      end
    end

    # The owner only watches the repository of a teammate's pull request.
    defp link(candidate) do
      if candidate["excerpt"] =~ "teammate's pull request", do: "subscribed", else: "named"
    end

    # An approval due today is a cost that lands within hours: the member
    # blocks Milo's launch.
    # A request that names its time ("by 2026-...Z") is due then.
    defp cost(candidate, "critical", now) when is_binary(now) do
      text = (candidate["excerpt"] || "") <> " " <> (get_in(candidate, ["context", "text"]) || "")

      if text =~ ~r/approve|Invitation/ do
        {:ok, now, _} = DateTime.from_iso8601(now)

        due =
          case Regex.run(~r/by (\d{4}-\d\d-\d\dT[\d:]+Z)/, text) do
            [_, at] -> at
            nil -> now |> DateTime.add(6, :hour) |> DateTime.to_iso8601()
          end

        if text =~ "Invitation",
          do: %{"cost" => "You miss the all-hands", "due" => due, "reversible" => false},
          else: %{"cost" => "Milo's launch stays blocked", "due" => due, "reversible" => true}
      else
        %{}
      end
    end

    defp cost(_candidate, _level, _now), do: %{}

    defp member_or_generic(input) do
      if Map.has_key?(input["contentSchema"]["properties"], "selected") do
        %{
          "selected" =>
            for candidate <- input["candidates"], candidate["title"] != "No work" do
              %{
                "id" => candidate["id"],
                "recommendation" => "Review " <> String.slice(candidate["title"], 0, 60)
              }
            end
            |> Enum.take(18)
        }
      else
        source = Enum.find(input["sources"], &(&1["app"] == "Slack")) || hd(input["sources"])
        reference = hd(source["references"])["id"]

        %{
          "title" => "Good morning",
          "paragraphs" => [
            [
              %{"text" => "Review "},
              %{"reference" => reference, "label" => "Q3 plan"},
              %{"text" => " before the next discussion."}
            ]
          ],
          "routines" => [
            %{
              "source" => source["source"],
              "layout" => "text",
              "items" => [
                %{
                  "parts" => [
                    %{"text" => "Review "},
                    %{"reference" => reference, "label" => "Q3 plan"}
                  ],
                  "action" => %{
                    "type" => "open_task_form",
                    "label" => "Review Q3 plan",
                    "prompt" => "Review the Q3 plan before the next discussion."
                  }
                }
              ]
            }
          ]
        }
      end
    end
  end

  defmodule MemberGmail do
    def get(_tenant) do
      state = SystemsRuntime.get_env(:comma_web, :member_gmail_test, %{})
      {:ok, if(state[:webhook], do: %{"webhook_configured" => true}, else: %{})}
    end

    def get_connected_account(_settings, id, _opts \\ []) do
      %{workspace: workspace} = SystemsRuntime.fetch_env!(:comma_web, :member_gmail_test)

      {:ok,
       %{
         "id" => id,
         "user_id" => workspace["default_group_id"],
         "toolkit" => %{"slug" => "gmail"},
         "status" => "ACTIVE"
       }}
    end

    def upsert_trigger(_settings, group, account, slug, config) do
      state = SystemsRuntime.fetch_env!(:comma_web, :member_gmail_test)
      SystemsRuntime.Proc.send(state.owner, {:upsert_trigger, group, account, slug, config})
      {:ok, %{"trigger_id" => "ti_member_gmail"}}
    end

    def create_proxy_session(_settings, group, account, "gmail", _opts) do
      state = SystemsRuntime.fetch_env!(:comma_web, :member_gmail_test)
      true = state.account == account and state.workspace["default_group_id"] == group
      {:ok, "member-gmail-session"}
    end

    def delete_proxy_session(_settings, "member-gmail-session"), do: :ok

    def proxy_execute(_settings, "member-gmail-session", request, _opts) do
      %{"toolkit_slug" => "gmail", "method" => "GET", "endpoint" => endpoint} = request
      "https://gmail.googleapis.com/gmail/v1/users/me" <> path = endpoint
      state = SystemsRuntime.fetch_env!(:comma_web, :member_gmail_test)

      message = fn id, subject, body ->
        text = %{
          "mimeType" => "text/plain",
          "headers" => [%{"name" => "Subject", "value" => subject}],
          "body" => %{"data" => Base.url_encode64(body, padding: false)}
        }

        # A mail with an attachment is multipart, the file fetched by its ID.
        payload =
          case Enum.find(Map.get(state, :arrived, []), &(&1.id == id)) do
            %{attachment: {name, data}} ->
              file = %{
                "mimeType" => "application/octet-stream",
                "filename" => name,
                "body" => %{"attachmentId" => "file-" <> id, "size" => byte_size(data)}
              }

              Map.merge(text, %{
                "mimeType" => "multipart/mixed",
                "body" => %{},
                "parts" => [text, file]
              })

            _ ->
              text
          end

        %{
          "id" => id,
          "threadId" => id,
          "internalDate" => "1000",
          "labelIds" => ~w(INBOX UNREAD IMPORTANT),
          "payload" => payload
        }
      end

      data =
        case URI.parse(path).path do
          "/profile" ->
            %{"emailAddress" => "member@example.com"}

          "/messages" ->
            %{"messages" => []}

          "/threads" ->
            stalled = if state[:stalled], do: "stalled", else: "missing"
            arrived = Enum.map(Map.get(state, :arrived, []), &%{"id" => &1.id})
            %{"threads" => arrived ++ [%{"id" => "readable"}, %{"id" => stalled}]}

          "/threads/stalled" ->
            SystemsClock.sleep(500)
            %{"id" => "stalled", "messages" => [message.("stalled", "Late", "Late mail")]}

          "/threads/readable" ->
            %{
              "id" => "readable",
              "messages" => [
                message.("readable", "Review release", "Please review the release plan.")
              ]
            }

          "/threads/missing" ->
            %{"id" => "missing", "messages" => [message.("missing", "Context missing", "")]}

          "/threads/" <> id ->
            mail = Enum.find(state.arrived, &(&1.id == id))
            %{"id" => id, "messages" => [message.(id, mail.subject, mail.body)]}

          # The full read of one message, with its thread above, and its file.
          "/messages/" <> rest ->
            case String.split(rest, "/attachments/") do
              [id, _file] ->
                SystemsRuntime.Proc.send(state.owner, {:attachment_read, id})
                %{attachment: {_name, data}} = Enum.find(state.arrived, &(&1.id == id))
                %{"data" => Base.url_encode64(data, padding: false)}

              [id] ->
                if state[:full_reads], do: SystemsRuntime.Proc.send(state.owner, {:full_read, id})
                mail = Enum.find(state.arrived, &(&1.id == id))
                message.(id, mail.subject, mail.body)
            end
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  # An Outlook mailbox with one error report whose details are in a JSON file.
  defmodule MemberOutlook do
    @graph "https://graph.microsoft.com/v1.0/me"
    @report ~s({"app": "ScreenCam 1.0.15", "error": "window mode capture failed"})

    def get(_tenant) do
      state = SystemsRuntime.get_env(:comma_web, :member_outlook_test, %{})
      {:ok, if(state[:webhook], do: %{"webhook_configured" => true}, else: %{})}
    end

    def upsert_trigger(_settings, group, account, slug, config) do
      state = SystemsRuntime.fetch_env!(:comma_web, :member_outlook_test)
      SystemsRuntime.Proc.send(state.owner, {:upsert_trigger, group, account, slug, config})
      {:ok, %{"trigger_id" => "ti_member_outlook"}}
    end

    def get_connected_account(_settings, id, _opts \\ []) do
      %{workspace: workspace} = SystemsRuntime.fetch_env!(:comma_web, :member_outlook_test)

      {:ok,
       %{
         "id" => id,
         "user_id" => workspace["default_group_id"],
         "toolkit" => %{"slug" => "outlook"},
         "status" => "ACTIVE"
       }}
    end

    def create_proxy_session(_settings, _group, _account, "outlook", _opts),
      do: {:ok, "member-outlook-session"}

    def delete_proxy_session(_settings, "member-outlook-session"), do: :ok

    def proxy_execute(_settings, "member-outlook-session", request, _opts) do
      %{"toolkit_slug" => "outlook", "method" => "GET", "endpoint" => @graph <> endpoint} =
        request

      state = SystemsRuntime.fetch_env!(:comma_web, :member_outlook_test)
      arrived = state[:arrived] || false

      report = %{
        "id" => "AAMkReport",
        "conversationId" => "conv-report",
        "webLink" => "https://outlook.office.com/mail/id/AAMkReport",
        "subject" => "Error report",
        "from" => %{"emailAddress" => %{"address" => "user@example.com"}},
        "receivedDateTime" => "2026-10-28T03:01:28Z",
        "sentDateTime" => "2026-10-28T03:01:28Z",
        "body" => %{
          "contentType" => "text",
          "content" => "Error in window mode, details in the file."
        },
        "hasAttachments" => true
      }

      data =
        case URI.parse(endpoint) do
          %URI{path: path} when path in [nil, ""] ->
            %{"id" => "graph-owner", "mail" => "member@example.com"}

          %URI{path: "/mailFolders/inbox/messages"} ->
            %{"value" => if(arrived, do: [report], else: [])}

          %URI{path: "/mailFolders/junkemail/messages"} ->
            %{"value" => []}

          %URI{path: "/mailFolders/SentItems/messages"} ->
            %{"value" => []}

          %URI{path: "/mailFolders/inbox"} ->
            %{"id" => "inbox", "parentFolderId" => "root"}

          %URI{path: "/calendarView"} ->
            %{"value" => []}

          %URI{path: "/messages/AAMkReport"} ->
            report

          %URI{path: "/messages", query: query} ->
            if is_binary(query) and
                 String.contains?(URI.decode_www_form(query), "isRead eq false"),
               do: %{"value" => []},
               else: %{"value" => [report]}

          %URI{path: "/messages/AAMkReport/attachments"} ->
            SystemsRuntime.Proc.send(state.owner, :attachments_listed)

            %{
              "value" => [
                %{
                  "@odata.type" => "#microsoft.graph.fileAttachment",
                  "id" => "att-1",
                  "name" => "report.json",
                  "contentType" => "application/octet-stream",
                  "size" => byte_size(@report),
                  "isInline" => false
                }
              ]
            }

          %URI{path: "/messages/AAMkReport/attachments/att-1"} ->
            %{"id" => "att-1", "contentBytes" => Base.encode64(@report)}
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  defmodule MemberSlack do
    def get(_tenant), do: {:ok, %{}}
    def list_connected_accounts(_settings, _group), do: {:ok, []}
    def list_connected_accounts_all(_settings, _group, _opts \\ []), do: {:ok, []}

    def get_connected_account(_settings, id) do
      %{workspace: workspace} = SystemsRuntime.fetch_env!(:comma_web, :member_slack_test)

      {:ok,
       %{
         "id" => id,
         "user_id" => workspace["default_group_id"],
         "toolkit" => %{"slug" => "slack"},
         "status" => "ACTIVE"
       }}
    end

    # The managed Slack member read, over Req, answered by this test's state.
    # Each request reports its Web API path to the test when asked.
    def call(conn) do
      conn = Plug.Conn.fetch_query_params(conn)
      path = "/api/" <> List.last(String.split(conn.request_path, "/"))
      state = SystemsRuntime.fetch_env!(:comma_web, :member_slack_test)
      if state[:reads], do: SystemsRuntime.Proc.send(state.reads, {:slack_read, path})

      case data(path, conn.query_params["query"], state) do
        :unavailable -> Plug.Conn.send_resp(conn, 502, "")
        data -> Req.Test.json(conn, data)
      end
    end

    defp data(path, query, state) do
      case {path, query} do
        {"/api/auth.test", nil} ->
          Map.merge(
            %{"ok" => true, "user_id" => "UCOMMALOCAL", "team_id" => "TCOMMALOCAL"},
            Map.get(state, :auth, %{})
          )

        {"/api/users.info", nil} ->
          %{"ok" => true, "user" => %{"name" => "comma-local-user"}}

        {"/api/search.messages", _query} when is_map_key(state, :search_error) ->
          %{"ok" => false, "error" => state.search_error}

        {"/api/search.messages", "<@UCOMMALOCAL> after:" <> _} ->
          search(
            Map.get(state, :mentions, [
              %{
                "text" => "https://example.com/plan\n<@UCOMMALOCAL> review the plan",
                "next" => %{"text" => "The revised plan is ready for review.", "ts" => "101"},
                "user" => "U999",
                "permalink" => "https://team.slack.com/archives/C123/p100"
              },
              %{
                "text" => "Unrelated team chatter",
                "user" => "U999",
                "permalink" => "https://team.slack.com/archives/C123/p200"
              }
            ])
          )

        {"/api/search.messages", "to:me after:" <> _} when is_map_key(state, :direct_error) ->
          :unavailable

        {"/api/search.messages", "to:me after:" <> _} ->
          if owner = state[:hold] do
            SystemsRuntime.Proc.send(owner, {:source_waiting, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :continue -> :ok
            end
          end

          search(Map.get(state, :direct, []))

        {"/api/search.messages", "is:thread with:<@UCOMMALOCAL> after:" <> _} ->
          search(Map.get(state, :threads, []))

        # The member's own messages name the channels where they work.
        {"/api/search.messages", "from:<@UCOMMALOCAL> after:" <> _} ->
          search(Map.get(state, :own, []))

        {"/api/search.messages", "in:#" <> _} ->
          search(Map.get(state, :channel, []))

        {"/api/conversations.replies", nil} ->
          %{"ok" => true, "messages" => Map.get(state, :replies, [])}

        {"/api/conversations.history", nil} ->
          %{"ok" => true, "messages" => Map.get(state, :history, [])}

        {"/api/conversations.info", nil} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "C123",
              "name" => "general",
              "is_channel" => true,
              "is_private" => false
            }
          }
      end
    end

    defp search(matches), do: %{"ok" => true, "messages" => %{"matches" => matches}}
  end

  # The member's GitHub reads, answered by this test's state: no assigned
  # work, review requests, mentions or open pull requests, only the inbox
  # and the issues and pull requests that it names.
  defmodule MemberGitHub do
    def call(conn) do
      state = SystemsRuntime.fetch_env!(:comma_web, :member_github_test)

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 1, "login" => "comma-local-user"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/notifications" ->
          Req.Test.json(conn, state.notifications)

        "/graphql" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          %{"query" => query} = request = Jason.decode!(body)
          variables = request["variables"] || %{}

          if query =~ "search(" do
            Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})
          else
            data =
              variables
              |> Map.keys()
              |> Enum.flat_map(fn
                "k" <> index ->
                  key =
                    "#{variables["o" <> index]}/#{variables["n" <> index]}#" <>
                      "#{variables["k" <> index]}"

                  [{"s" <> index, %{"issueOrPullRequest" => state[:subjects][key]}}]

                _ ->
                  []
              end)
              |> Map.new()

            Req.Test.json(conn, %{"data" => data})
          end

        "/v1/local-oauth/slack/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UCOMMALOCAL", "team_id" => "T1"})

        "/v1/local-oauth/slack/api/conversations.replies" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => Map.get(state, :slack_replies, [])})

        "/v1/local-oauth/slack/api/conversations.history" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => Map.get(state, :slack_history, [])})

        # The screening reads a matter's links first; this test records none unless given.
        "/repos/" <> rest ->
          case state[:repos][rest] do
            %{} = payload -> Req.Test.json(conn, payload)
            _ -> conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})
          end
      end
    end
  end

  # Collection tests observe the durable handoff, not a second LLM turn.
  defmodule RouterDelivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(_agent, _payload, _opts), do: {:ok, :queued}
  end

  defmodule NoCredits do
    def before_llm_call(_fact),
      do: {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}
  end

  defmodule UnavailableBilling do
    def before_llm_call(_fact),
      do: {:error, {:billing_unavailable, %{reason: "fee_control_error"}}}
  end

  defmodule AllowedCredits do
    def before_llm_call(_fact), do: {:ok, %{allowed?: true}}
  end

  defmodule BumpAttemptAndDeny do
    import Ecto.Query, only: [from: 2]

    def before_llm_call(_fact) do
      if job_id = SystemsRuntime.get_env(:comma_web, :bump_attempt_job_id) do
        Comma.Repo.update_all(
          from(j in Oban.Job, where: j.id == ^job_id),
          inc: [attempt: 1]
        )
      end

      {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}
    end
  end

  defmodule RecordOnlyZeroBalanceMeter do
    def before_llm_call(fact) do
      if fact[:settlement] == "record" do
        if owner = SystemsRuntime.get_env(:comma_web, :record_only_meter_owner) do
          SystemsRuntime.Proc.send(owner, {:meter_before, fact})
        end

        {:ok, %{allowed?: true}}
      else
        {:error, {:billing_unavailable, %{allowed?: false, reason: "insufficient_credits"}}}
      end
    end

    def after_llm_call(_fact), do: :ok
  end

  defmodule RecordSettlementDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      questions = request["questions"] || %{}

      answers =
        cond do
          Map.has_key?(questions, "active_login_code") ->
            %{"active_login_code" => %{"type" => "noul", "noul" => 0.96}}

          Map.has_key?(questions, "category") ->
            %{
              "category" => %{
                "type" => "choice",
                "choice" => "automated_noise",
                "confidence" => 0.96,
                "probabilities" => %{
                  "automated_noise" => 0.96,
                  "legitimate_or_protected" => 0.04
                }
              }
            }

          true ->
            %{
              "gate" => %{
                "type" => "choice",
                "choice" => "quiet",
                "confidence" => 0.96,
                "probabilities" => %{"quiet" => 0.96, "escalate" => 0.04}
              },
              "role" => %{
                "type" => "choice",
                "choice" => "reference",
                "confidence" => 0.96,
                "probabilities" => %{
                  "act" => 0.01,
                  "waiting" => 0.01,
                  "calendar" => 0.01,
                  "someday" => 0.01,
                  "reference" => 0.96
                }
              },
              "decision" => %{
                "type" => "choice",
                "choice" => "briefing",
                "confidence" => 0.96,
                "probabilities" => %{
                  "interrupt" => 0.01,
                  "ask" => 0.01,
                  "signal" => 0.01,
                  "briefing" => 0.92,
                  "resolved" => 0.04,
                  "unclear" => 0.01
                }
              },
              "already_handled" => %{"type" => "noul", "noul" => 0.05}
            }
        end

      response = %{
        "model" => "fixture",
        "answers" => answers,
        "usage" => %{"input_tokens" => 10, "output_tokens" => 1}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end
  end

  def setup_local_recommendation_flow! do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, RouterDelivery)
    on_exit(fn -> restore_env(:salix_im, :agent_delivery_mod, previous_delivery) end)
    # A scheduled briefing wakes the Router. Its turn is out of scope here and
    # must not run into the next test's model fixture.
    on_exit(fn -> SalixAgent.TestSupport.stop_all_agents() end)
    Req.Test.set_req_test_to_shared()
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)
    :ok
  end

  def profile_id(f) do
    {:ok, profile} =
      Comma.Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    profile.id
  end

  def member_fixture! do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn -> restore_env(:comma_web, :recommendation_oauth_http_options, previous) end)
    id = "member-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connection = %{
      "connection_id" => id,
      "provider" => "linear",
      "tenant" => workspace["salix_tenant_id"],
      "status" => "active",
      "access_token" => "member-token",
      "scopes" => ["read"],
      "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
      "metadata" => %{
        "metadata" => %{"actor" => "user", "viewer_id" => "viewer", "workspace_id" => "org"}
      }
    }

    :ok = SalixStore.OAuth.put(id, connection)

    {:ok, binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "linear",
        "linear",
        id
      )

    source = %{
      "appId" => "linear",
      "appName" => "Linear",
      "label" => "Linear",
      "kind" => "managed_oauth",
      "enabled" => true,
      "connectionId" => binding["binding_id"]
    }

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, profile} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {user, workspace, profile, token, connection}
  end

  def member_response(issues) do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    issues =
      Enum.map(issues, fn
        %{} = issue -> Map.put_new(issue, "updatedAt", now)
        other -> other
      end)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "data" => %{
          "organization" => %{"id" => "org"},
          "viewer" => %{"id" => "viewer", "assignedIssues" => %{"nodes" => issues}},
          "notifications" => %{"nodes" => []}
        }
      })
    end)
  end

  def generation_fixture!(protocol \\ "chat_completions") do
    enable_local_recommendation_mock!()
    configure_local_llm!(protocol)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "routine-job-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    connect_slack!(user, workspace)
    assert {:ok, _} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    previous = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, DraftLLM)
    start_supervised!({DraftLLM, SystemsRuntime.Proc.self()})
    on_exit(fn -> restore_env(:salix_agent, :llm, previous) end)
    {:ok, session} = Comma.Accounts.create_session(user["id"])
    {user, workspace, profile, session["token"]}
  end

  def request(method, workspace, token, suffix, body \\ %{}) do
    conn(
      method,
      "/v1/comma/workspaces/#{workspace["id"]}/recommendations#{suffix}",
      Jason.encode!(body)
    )
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  def enable_local_recommendation_mock! do
    keys = [
      {:salix_web, :local_oauth_mock},
      {:salix_web, :public_base_url},
      {:salix_web, :composio_client_mod},
      {:salix_web, :composio_settings_mod},
      {:salix_agent, :composio_client_mod},
      {:salix_agent, :composio_store_mod},
      {:salix_store, :oauth_endpoint_overrides},
      {:salix_mcp, :remote_target_overrides},
      {:salix_mcp, :private_http_target_allowlist}
    ]

    previous = Map.new(keys, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)
    base_url = SalixWeb.Application.base_url()

    SystemsRuntime.put_env(:salix_web, :public_base_url, base_url)
    assert {:ok, %{enabled: true}} = SalixWeb.LocalOAuthMock.set_enabled(true)

    on_exit(fn ->
      _ = SalixWeb.LocalOAuthMock.set_enabled(false)
      Enum.each(previous, fn {{app, key}, value} -> restore_env(app, key, value) end)
    end)
  end

  # The deterministic local LLM as the platform model the Workspace's Agents follow.
  def configure_local_llm!(protocol \\ "chat_completions"),
    do: configure_platform_llm!("gpt-local-dev", protocol, "http://llm-mock:23123")

  def configure_platform_llm!(model, protocol, base_url) do
    platform = SalixAgent.AccountPool.platform_tenant()

    {:ok, profile} =
      SalixAgent.AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-local-dev-only-0123456789",
        "base_url" => base_url,
        "protocol" => protocol,
        "models" => [model]
      })

    {:ok, previous} = SalixAgent.PlatformModels.get()

    on_exit(fn ->
      {:ok, _} = SalixAgent.PlatformModels.put(previous)

      SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [
        profile["id"]
      ])
    end)

    entry = %{"profile_id" => profile["id"], "model" => model, "protocol" => protocol}

    tiers =
      Map.merge(previous["tiers"] || %{}, %{"router" => entry, "worker" => entry})

    {:ok, _} = SalixAgent.PlatformModels.put(Map.put(previous, "tiers", tiers))
  end

  def disable_proactive_direct_home! do
    prev = SystemsRuntime.get_env(:comma_web, :proactive_direct_home_enabled)
    SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, false)

    on_exit(fn ->
      restore_env(:comma_web, :proactive_direct_home_enabled, prev)
    end)
  end

  # The owner's managed Slack source in member mode, with a recorded
  # baseline. Each collection only records the pool; the proactive consumer
  # runs when the test says.
  def withdrawal_fixture! do
    disable_proactive_direct_home!()
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]
    slack = %{workspace: workspace, account: account}
    SystemsRuntime.put_env(:comma_web, :member_slack_test, slack)
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    group = workspace["default_group_id"]

    collect = fn direct ->
      SystemsRuntime.put_env(:comma_web, :member_slack_test, Map.put(slack, :direct, direct))
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    end

    check = fn -> perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id}) end

    pending = fn ->
      Enum.map(Comma.MemberSourceItems.pending(profile.id, 24), & &1.url)
    end

    router_inputs = fn ->
      {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      Enum.filter(messages, &is_map(&1["agent_input"]))
    end

    approval = fn ts ->
      %{
        "text" => "<@UCOMMALOCAL> can you approve the launch today?",
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    settings = fn enabled ->
      current = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)

      %{
        "schedule" => %{
          "enabled" => current.schedule_enabled,
          "hour" => current.schedule_hour,
          "minute" => current.schedule_minute,
          "timezone" => current.timezone
        },
        "autoEnableNewSources" => current.auto_enable_new_sources,
        "sources" => [%{"connectionId" => account, "enabled" => enabled}]
      }
    end

    collect.([])

    %{
      user: user,
      workspace: workspace,
      account: account,
      collect: collect,
      check: check,
      pending: pending,
      router_inputs: router_inputs,
      approval: approval,
      settings: settings,
      user: user
    }
  end

  # The built-in Slack plugin's managed authorization through the local OAuth
  # mock: the Group binding carries the member stamp and the local identity.
  def connect_slack!(user, workspace) do
    # The plugin's Slack MCP binding needs the built-in definitions, which an
    # earlier suite may have cleared with its storage backend.
    {:ok, _} = SalixMCP.Builtins.seed_builtin_definitions()

    assert {:ok, install} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], "slack")

    state =
      install["authorization"]["authorizationUrl"]
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")

    SalixWeb.OAuthFlow.handle_callback("slack", %{"state" => state, "code" => "test"})

    assert {:ok, %{"plugin" => %{"installed" => true}}} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], "slack", %{
               "verify_only" => true,
               "authorization_state" => install["authorization"]["state"]
             })

    workspace["default_group_id"]
    |> Salix.Control.OAuthBindings.list()
    |> Enum.find(&(&1["provider"] == "slack" and &1["alias"] == "slack"))
  end

  # Removing the plugin disconnects the managed grant, like the owner's
  # Disconnect in Plugins.
  def disconnect_slack!(user, workspace) do
    assert {:ok, _} = CommaWeb.PluginConnections.uninstall(user, %{}, workspace["id"], "slack")
  end

  # The built-in GitHub plugin's managed authorization through the local OAuth
  # mock, like connect_slack!/2.
  def connect_github!(user, workspace) do
    assert {:ok, install} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], "github")

    state =
      install["authorization"]["authorizationUrl"]
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")

    SalixWeb.OAuthFlow.handle_callback("github", %{"state" => state, "code" => "test"})

    assert {:ok, %{"plugin" => %{"installed" => true}}} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], "github", %{
               "verify_only" => true,
               "authorization_state" => install["authorization"]["state"]
             })
  end

  # Managed GitHub member reads go to the MemberGitHub stub instead of the API.
  def member_github_http!(state) do
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    SystemsRuntime.put_env(:comma_web, :member_github_test, state)
    Req.Test.set_req_test_to_shared()
    Req.Test.stub(MemberGitHub, &MemberGitHub.call/1)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, MemberGitHub}
    )

    on_exit(fn ->
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
      SystemsRuntime.delete_env(:comma_web, :member_github_test)
    end)
  end

  # Managed Slack reads go to the MemberSlack stub instead of the Web API.
  def connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id) do
    :ok =
      SalixStore.OAuth.put(slack_conn_id, %{
        "connection_id" => slack_conn_id,
        "provider" => "slack",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "slack-token",
        "scopes" => ["search:read", "channels:history", "chat:write"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{
          "metadata" => %{"authed_user_id" => "UMEMBER", "team_id" => "TWORKSPACE"}
        }
      })

    :ok =
      SalixStore.OAuth.put(github_conn_id, %{
        "connection_id" => github_conn_id,
        "provider" => "github",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "github-token",
        "scopes" => ["repo"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member"}}
      })

    {:ok, slack_binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "slack",
        "slack",
        slack_conn_id
      )

    {:ok, github_binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "github",
        "github",
        github_conn_id
      )

    sources = [
      %{
        "appId" => "slack",
        "appName" => "Slack",
        "label" => "Slack",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => slack_binding["binding_id"]
      },
      %{
        "appId" => "github",
        "appName" => "GitHub",
        "label" => "GitHub",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => github_binding["binding_id"]
      }
    ]

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, sources)
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
  end

  def use_member_slack! do
    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberSlack)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_slack_test)
    end)

    member_slack_http!()
  end

  def member_slack_http! do
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()
    Req.Test.stub(MemberSlack, &MemberSlack.call/1)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, MemberSlack}
    )

    on_exit(fn -> restore_env(:comma_web, :recommendation_oauth_http_options, previous) end)
  end

  def restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)

  def restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  def night_zone(now) do
    Enum.find(["Asia/Tokyo", "Europe/London", "America/Los_Angeles"], fn zone ->
      DateTime.shift_zone!(now, zone).hour in [22, 23, 0, 1, 2, 3, 4, 5, 6, 7, 8]
    end)
  end

  # Oban's test queue does not run a producer. Persist its claim and result on
  # the actual enqueued row, with the same virtual clock as the worker.
  def run_probe(job) do
    row = Comma.Repo.get!(Oban.Job, job.id)
    now = SystemsClock.utc_now()

    running =
      row
      |> Ecto.Changeset.change(
        state: "executing",
        attempted_at: now,
        attempt: row.attempt + 1,
        inserted_at: if(row.attempt == 0, do: now, else: row.inserted_at)
      )
      |> Comma.Repo.update!()

    result = CommaWeb.ProactiveCheck.perform(running)

    updates =
      case result do
        {:cancel, reason} ->
          [
            state: "cancelled",
            cancelled_at: SystemsClock.utc_now(),
            errors: [%{"error" => inspect(reason)}]
          ]

        {:snooze, seconds} ->
          [
            state: "scheduled",
            max_attempts: row.max_attempts + 1,
            scheduled_at: DateTime.add(now, seconds)
          ]
      end

    Comma.Repo.update!(Ecto.Changeset.change(running, updates))
    result
  end

  def stall_notices(f) do
    group = f.workspace["default_group_id"]
    {:ok, _, _, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group, home)
    Enum.filter(messages, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))
  end

  def authorized_preview(workspace, sources, href, source_id) do
    viewer = workspace["owner_user_id"] || "test-viewer"
    workspace = Map.put(workspace, "owner_user_id", viewer)
    CommaWeb.RecommendationLinkPreview.preview(workspace, sources, href, source_id, viewer)
  end

  # The toolkit's one consent receipt, or nil.
  def consented(workspace_id, user_id, toolkit) do
    case Comma.MemberSourceConsents.toolkit_bindings(workspace_id, user_id, toolkit) do
      [] -> nil
      [receipt] -> receipt
    end
  end
end
