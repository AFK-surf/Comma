defmodule CommaWeb.LocalRecommendationFlowTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo
  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test
  alias Comma.Recommendations
  alias Comma.Workers.RecommendationGenerate
  alias CommaWeb.{RecommendationRuntime, RecommendationSourceCollector}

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
      input = Jason.decode!(List.last(messages).content)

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

  defmodule CrashedSource do
    def get_connected_account(settings, id),
      do: SalixWeb.LocalComposioMock.get_connected_account(settings, id)

    def create_proxy_session(_settings, _group, _id, "googledrive", _opts),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)

    def create_proxy_session(settings, group, id, toolkit, opts),
      do: SalixWeb.LocalComposioMock.create_proxy_session(settings, group, id, toolkit, opts)

    def proxy_execute(settings, session_id, params, opts),
      do: SalixWeb.LocalComposioMock.proxy_execute(settings, session_id, params, opts)

    def delete_proxy_session(settings, session_id),
      do: SalixWeb.LocalComposioMock.delete_proxy_session(settings, session_id)

    def execute_tool(settings, tool, group, args, opts),
      do: SalixWeb.LocalComposioMock.execute_tool(settings, tool, group, args, opts)
  end

  defmodule AllCrashedSources do
    def get_connected_account(_settings, _id),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)

    def create_proxy_session(_settings, _group, _id, _toolkit, _opts),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)

    def execute_tool(_settings, _tool, _group, _args, _opts),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)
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

  setup do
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

  test "Gmail partial context publishes readable work and a source warning" do
    {user, workspace, profile, token} = generation_fixture!()
    # The local account fixture already exposes Gmail through Composio discovery.
    # Gmail is not a native PluginStore definition.
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    assert source
    account = source["connectionId"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, %{
      workspace: workspace,
      account: account
    })

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    assert {:ok, %{facts: [fact], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    assert [%{"messageId" => "readable"}] = fact["data"]["messages"]
    assert failure["sourceId"] == account
    assert failure["message"] =~ "member_source_context_unavailable"
    refute inspect(fact) =~ "source_warnings"
    refute inspect(fact) =~ "member_source_context_unavailable"

    response = request(:post, workspace, token, "/refresh")
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert envelope["snapshot"]["cards"] != []

    assert [%{"code" => "partial_sources", "sourceIds" => [^account]}] =
             envelope["snapshot"]["warnings"]

    assert [{messages, [], _opts}] = DraftLLM.requests()
    assert [candidate] = Jason.decode!(List.last(messages).content)["candidates"]
    assert candidate["context"]["text"] =~ "Please review the release plan."
    refute inspect(messages) =~ "source_warnings"
    refute inspect(messages) =~ "member_source_context_unavailable"
  end

  test "a stalled Gmail read ends at the source deadline and keeps readable mail" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, %{
      workspace: workspace,
      account: account,
      stalled: true
    })

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    # The stalled thread outlasts the source budget; the readable one is kept.
    assert {:ok, %{facts: [fact], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"],
               source_timeout_ms: 100
             )

    assert [%{"messageId" => "readable"}] = fact["data"]["messages"]
    assert failure["sourceId"] == account
    assert failure["message"] =~ "member_source_context_unavailable"
  end

  test "one source crash publishes healthy work with a warning through the HTTP boundary" do
    {_user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, CrashedSource)
    on_exit(fn -> restore_env(:salix_web, :composio_client_mod, previous) end)

    drive_source = Enum.find(profile.sources, &(&1["appId"] == "googledrive"))
    assert drive_source != nil

    response = request(:post, workspace, token, "/refresh")
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run_id)
    envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert envelope["snapshot"]["cards"] != []

    assert [%{"code" => "partial_sources", "sourceIds" => warning_sources}] =
             envelope["snapshot"]["warnings"]

    assert warning_sources == [drive_source["connectionId"]]

    assert length(DraftLLM.requests()) == 1

    # Every source fails: the Composio ones through the client, the managed
    # Slack one at the Web API.
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, AllCrashedSources)
    previous_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()
    Req.Test.stub(AllCrashedSources, fn conn -> Plug.Conn.send_resp(conn, 500, "") end)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, AllCrashedSources}
    )

    on_exit(fn ->
      restore_env(:comma_web, :recommendation_oauth_http_options, previous_http)
    end)

    SystemsClock.advance(61_000)
    retry = request(:post, workspace, token, "/refresh")
    retry_id = Jason.decode!(retry.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => retry_id}})
    retained = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert retained["state"] == "stale"
    assert retained["lastError"] == "source_collection_failed"
    assert retained["snapshot"] == envelope["snapshot"]
    assert length(DraftLLM.requests()) == 1
  end

  test "Responses Routine generation sends the member selection schema in-prompt without tools" do
    {_user, workspace, _profile, token} = generation_fixture!("responses")
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert [{messages, [], opts}] = DraftLLM.requests()

    body =
      SalixVerifiedKernel.Provider.body(
        "responses",
        SalixLlm.ProviderConfig.resolve(opts),
        messages,
        [],
        "stream"
      )
      |> Jason.decode!()

    refute get_in(body, ["text", "format"])
    refute Map.has_key?(body, "tools")
    input = Jason.decode!(List.last(messages).content)
    assert input["contentSchema"] == Comma.RecommendationMemberSelection.schema()
  end

  test "HTTP refresh durably queues work before collection and publishes one stateless model response" do
    {user, workspace, profile, token} = generation_fixture!()
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert DraftLLM.requests() == []
    assert_enqueued(worker: RecommendationGenerate, args: %{run_id: run_id})
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})

    assert {:ok, %{run: %{status: "published", metrics: metrics}}} =
             Recommendations.run_context(run_id)

    # The settled run keeps the counts of what it read, sent, and published.
    assert %{
             "variant" => "member",
             "sources" => %{"collected" => collected},
             "model" => %{"inputBytes" => input_bytes},
             "projection" => %{"cards" => cards_count}
           } = metrics

    assert cards_count >= 1
    assert collected >= 1 and map_size(metrics["bound"]) == collected
    assert Enum.all?(Map.values(metrics["bound"]), &is_integer(&1["kept"]))
    assert input_bytes > 0
    assert [{messages, [], opts}] = DraftLLM.requests()
    assert length(messages) == 2
    assert opts["entrypoint"] == "comma_recommendation"
    assert opts["billing_context"]["product_owner_id"] == workspace["id"]
    assert is_nil(profile.agent_id)
    assert {:ok, envelope} = Recommendations.get(user, %{}, workspace["id"])
    assert Comma.RecommendationContract.validate(envelope["snapshot"]) == :ok
    assert Enum.any?(envelope["snapshot"]["cards"], &(&1["title"] == "Slack"))
    refute Enum.any?(envelope["snapshot"]["summary"], &String.contains?(&1["text"] || "", "\\n"))
    # Replaying durable work after its commit must not buy another model call.
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert length(DraftLLM.requests()) == 1
  end

  test "HTTP refresh exposes exhausted credits and can publish after billing recovers" do
    {_user, workspace, _profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert DraftLLM.requests() == []

    envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert envelope["state"] == "error"
    assert envelope["snapshot"] == nil
    assert envelope["lastError"] == "insufficient_credits"

    restore_env(:salix_agent, :llm_metering_mod, previous)
    SystemsClock.advance(61_000)
    retry = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => retry["run"]["id"]}})

    recovered = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert recovered["state"] == "fresh"
    assert recovered["lastError"] == nil
    assert length(DraftLLM.requests()) == 1
  end

  test "HTTP refresh keeps billing outages within the public failure contract" do
    {_user, workspace, _profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, UnavailableBilling)

    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert DraftLLM.requests() == []

    assert {:ok, %{run: run}} = Recommendations.run_context(run_id)
    assert run.error == inspect({:billing_unavailable, "fee_control_error"})

    response = request(:get, workspace, token, "")
    assert response.status == 200
    envelope = Jason.decode!(response.resp_body)
    assert envelope["state"] == "error"
    assert envelope["lastError"] == "failed"
  end

  test "DeepSeek member refresh publishes through its supported chat response format" do
    {user, workspace, _profile, token} = generation_fixture!()
    configure_platform_llm!("deepseek-flash", "chat_completions", "https://api.deepseek.com")

    DraftLLM.mode(:deepseek_chat)
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})

    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run_id)
    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert Comma.RecommendationContract.validate(snapshot) == :ok
    assert snapshot["cards"] != []
    assert length(DraftLLM.requests()) == 1
  end

  test "HTTP reads expose expired pending and running work without executing a worker" do
    {_user, workspace, _profile, token} = generation_fixture!()
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert Jason.decode!(request(:get, workspace, token, "").resp_body)["state"] == "refreshing"

    for status <- ~w(pending running) do
      run = Comma.Repo.get!(Comma.Data.RecommendationRun, run_id)

      run
      |> Ecto.Changeset.change(
        status: status,
        inserted_at: DateTime.add(SystemsClock.utc_now(), -480, :second)
      )
      |> Comma.Repo.update!()

      response = request(:get, workspace, token, "")
      assert response.status == 200
      envelope = Jason.decode!(response.resp_body)
      assert envelope["state"] == "error"
      assert envelope["lastError"] == "timed_out"
      assert envelope["snapshot"] == nil
      # Reads derive expiry, but do not take the worker's durable settlement role.
      assert Comma.Repo.get!(Comma.Data.RecommendationRun, run_id).status == status
      assert DraftLLM.requests() == []
    end

    replacement = request(:post, workspace, token, "/refresh")
    assert replacement.status == 202
    envelope = Jason.decode!(request(:get, workspace, token, "").resp_body)
    assert envelope["state"] == "refreshing"
    assert envelope["lastError"] == nil
  end

  test "HTTP reads retain the valid snapshot as stale when a refresh expires in the queue" do
    {_user, workspace, _profile, token} = generation_fixture!()
    first = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first["run"]["id"]}})

    original = Jason.decode!(request(:get, workspace, token, "").resp_body)
    assert original["state"] == "fresh"
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]

    Comma.Repo.get!(Comma.Data.RecommendationRun, run_id)
    |> Ecto.Changeset.change(inserted_at: DateTime.add(SystemsClock.utc_now(), -3_600, :second))
    |> Comma.Repo.update!()

    response = request(:get, workspace, token, "")
    assert response.status == 200
    envelope = Jason.decode!(response.resp_body)
    assert envelope["state"] == "stale"
    assert envelope["lastError"] == "timed_out"
    assert envelope["snapshot"] == original["snapshot"]
    assert Comma.Repo.get!(Comma.Data.RecommendationRun, run_id).status == "pending"
    assert length(DraftLLM.requests()) == 1

    assert :ok =
             Comma.Workers.RecommendationRunTimeout.perform(%Oban.Job{
               args: %{"run_id" => run_id}
             })

    assert Jason.decode!(request(:get, workspace, token, "").resp_body) == envelope
  end

  test "a slow model does not block reads or another refresh and its late result cannot publish" do
    {user, workspace, _profile, token} = generation_fixture!()
    first = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))
    DraftLLM.mode(:hold)

    task =
      SystemsRuntime.Task.async(fn ->
        RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first["run"]["id"]}})
      end)

    settle_receive({:model_waiting, model})
    assert request(:get, workspace, token, "").status == 200
    second = request(:post, workspace, token, "/refresh")
    assert second.status == 202
    second_id = Jason.decode!(second.resp_body)["run"]["id"]
    SystemsRuntime.Proc.send(model, :continue)
    assert :ok = settled_await(task)

    assert {:ok, %{run: %{status: "superseded"}}} =
             Recommendations.run_context(first["run"]["id"])

    DraftLLM.mode(:normal)
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_id}})
    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert snapshot["generation"] == Jason.decode!(second.resp_body)["run"]["generation"]
    assert Enum.all?(DraftLLM.requests(), fn {messages, _, _} -> length(messages) == 2 end)
  end

  test "invalid model content ends one run and keeps the last valid snapshot" do
    {user, workspace, _profile, token} = generation_fixture!()
    first = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first["run"]["id"]}})

    DraftLLM.mode(:invalid)
    second = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second["run"]["id"]}})

    assert {:ok, %{run: %{status: "failed", error: ":invalid_briefing_content"}}} =
             Recommendations.run_context(second["run"]["id"])

    assert {:ok, %{"state" => "stale", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert snapshot["generation"] == first["run"]["generation"]
    assert length(DraftLLM.requests()) == 2
  end

  test "queued work cannot read sources or call a model after workspace access is revoked" do
    {_user, workspace, _profile, token} = generation_fixture!()
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]

    Comma.Repo.delete_all(
      from(m in Comma.Data.WorkspaceMembership, where: m.workspace_id == ^workspace["id"])
    )

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert DraftLLM.requests() == []

    assert {:ok, %{run: %{status: "failed", error: ":workspace_unavailable"}}} =
             Recommendations.run_context(run_id)
  end

  test "member generation publishes only assigned work and hides it after account revocation" do
    {user, workspace, profile, token, connection} = member_fixture!()

    preferences = %{
      "autoEnableNewSources" => profile.auto_enable_new_sources,
      "schedule" => %{
        "enabled" => profile.schedule_enabled,
        "hour" => profile.schedule_hour,
        "minute" => profile.schedule_minute,
        "timezone" => profile.timezone
      },
      "relevanceMode" => "member"
    }

    saved = request(:patch, workspace, token, "/settings", preferences)
    assert saved.status == 200

    member_response([
      %{
        "id" => "mine",
        "title" => "My task",
        "url" => "https://linear.app/team/issue/mine",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"},
        "description" => "## Plan\n\nShip  it"
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: stored}} = Recommendations.run_context(run["id"])
    assert stored.status == "published"
    assert stored.relevance_mode == "member"
    assert stored.metrics["variant"] == "member"
    assert [{messages, [], opts}] = DraftLLM.requests()
    refute Map.has_key?(opts, "response_format")

    input = Jason.decode!(List.last(messages).content)
    assert [candidate] = input["candidates"]
    assert candidate["title"] == "My task"
    assert candidate["url"] == "https://linear.app/team/issue/mine"
    refute Map.has_key?(candidate, "excerpt")

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert snapshot != nil
    refute Map.has_key?(snapshot, "memberSubject")
    assert [card] = snapshot["cards"]
    assert [item] = card["items"]
    prompt_id = item["action"]["promptId"]
    assert [%{"link" => %{"promptId" => ^prompt_id}}] = item["parts"]
    assert snapshot["prompts"][prompt_id]["objective"] == "Review My task"
    # The hover quotes what the issue says, line by line, without markdown marks.
    assert snapshot["prompts"][prompt_id]["context"] == "My task\nPlan\nShip it"

    {:ok, %{run: newer}} = Recommendations.request_refresh(user, %{}, workspace["id"])

    {:ok, collection} =
      RecommendationSourceCollector.collect(workspace, profile.sources,
        member_user_id: user["id"]
      )

    {:ok, _} =
      Recommendations.record_source_evidence(newer["id"], collection.facts, collection.failures)

    newer_snapshot = Map.put(snapshot, "generation", newer["generation"])

    :ok =
      SalixStore.OAuth.put(connection["connection_id"], Map.put(connection, "status", "revoked"))

    assert {:ok, {:superseded, _}} = Recommendations.publish(newer["id"], newer_snapshot)
    assert {:ok, %{"snapshot" => nil}} = Recommendations.get(user, %{}, workspace["id"])
    response = request(:get, workspace, token, "")
    assert Jason.decode!(response.resp_body)["snapshot"] == nil

    assert Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id).schedule_hour ==
             profile.schedule_hour
  end

  test "the member's Router judges with its own model and identity" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()
    # A stored default Worker with another model must not judge member work.
    workspace = CommaWeb.TestWorkers.with_default_worker!(workspace)
    archive = SystemsRuntime.get_env(:salix_agent, :event_archive_mod)
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, DraftLLM)
    on_exit(fn -> restore_env(:salix_agent, :event_archive_mod, archive) end)

    # The member's own endpoint serves both models.
    assert {:ok, _profile} =
             SalixAgent.AccountPool.create(workspace["salix_tenant_id"], %{
               "credential_kind" => "provider_api_key",
               "source" => "custom",
               "api_key" => "sk-local-dev-only-0123456789",
               "base_url" => "https://models.example.test/v1",
               "protocol" => "chat_completions",
               "models" => ["router-judge", "worker-model"]
             })

    for {role, model} <- [{"router", "router-judge"}, {"worker", "worker-model"}] do
      assert {:ok, _} =
               Comma.Salix.Client.update_workspace_agent_model(workspace, role, %{
                 "kind" => "catalog",
                 "model" => model,
                 "allow_paid" => true
               })
    end

    # The local mock substitutes one deterministic model for every Agent.
    assert {:ok, %{enabled: false}} = SalixWeb.LocalOAuthMock.set_enabled(false)

    member_response([
      %{
        "id" => "release",
        "title" => "Release checks",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [{_messages, [], opts}] = DraftLLM.requests()
    assert opts["model"] == "router-judge"
    refute Map.has_key?(opts, "response_format")

    assert [_ | _] =
             archived =
             Enum.filter(
               DraftLLM.archives(),
               &(&1.boundary == :llm_request and &1.round_id == run["id"])
             )

    for fact <- archived do
      assert fact.agent_id == workspace["router_agent_id"]
      assert fact.tenant_id == workspace["salix_tenant_id"]
    end
  end

  test "member judgment rejects unrelated prose with a legitimate reference instead of publishing it" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "pay",
        "title" => "Fix payment checkout",
        "url" => "https://linear.app/team/issue/PAY-1",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    DraftLLM.mode(:unrelated)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: stored}} = Recommendations.run_context(run["id"])
    assert stored.status == "failed"
    assert {:ok, envelope} = Recommendations.get(user, %{}, workspace["id"])
    assert envelope["snapshot"] == nil
  end

  test "the Router's order is the briefing order and malformed rows drop alone" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second Third), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end) ++
        [
          %{
            "id" => "skip",
            "title" => "No work",
            "url" => "https://linear.app/team/issue/skip",
            "assignee" => %{"id" => "viewer"},
            "state" => %{"type" => "started"}
          }
        ]
    )

    objectives = fn ->
      assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
               Recommendations.get(user, %{}, workspace["id"])

      Enum.map(hd(snapshot["cards"])["items"], fn item ->
        snapshot["prompts"][item["action"]["promptId"]]["objective"]
      end)
    end

    DraftLLM.mode(:reordered)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [{messages, [], _}] = DraftLLM.requests()
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    assert Enum.map(candidates, & &1["title"]) == ["First", "Second", "Third", "No work"]
    assert objectives.() == ["Review Third", "Review Second", "Review First"]

    # An unknown ID, a repeated ID and a URL title each remove only their row.
    DraftLLM.mode(:malformed_rows)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert objectives.() == ["Review First", "Review Third"]
  end

  test "a Router answer after inline reasoning or in a code block publishes" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "release",
        "title" => "Release checks",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    for mode <- [:thinking, :fenced] do
      DraftLLM.mode(mode)
      {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
      assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
      assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    end
  end

  test "a dismissed item leaves the briefing at once and is not offered to the Router again" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end)
    )

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    [card] = snapshot["cards"]

    links =
      for item <- card["items"], %{"kind" => "inline-link", "link" => l} <- item["parts"], do: l

    second = Enum.find(links, &(&1["href"] == "https://linear.app/team/issue/Second"))

    assert {:error, :invalid_recommendation_dismissal} =
             Recommendations.dismiss(user, %{}, workspace["id"], second["sourceId"], "")

    assert {:ok, %{"state" => "fresh", "snapshot" => dismissed}} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               second["sourceId"],
               second["href"]
             )

    # The row, its prompt and its attention item leave. The summary keeps its
    # lead-in and the other item's clause, now its last.
    assert [%{"items" => [only]}] = dismissed["cards"]

    assert [
             %{
               "kind" => "inline-link",
               "link" => %{"href" => "https://linear.app/team/issue/First"}
             }
           ] =
             only["parts"]

    assert [
             %{"kind" => "markdown", "text" => lead},
             %{
               "kind" => "inline-link",
               "link" => %{"href" => "https://linear.app/team/issue/First"}
             },
             %{"kind" => "markdown", "text" => "."}
           ] = dismissed["summary"]

    [title, _] = String.split(hd(snapshot["summary"])["text"], "\n\n", parts: 2)
    assert String.starts_with?(lead, title <> "\n\n")
    assert String.ends_with?(lead, "Review First ")
    refute lead =~ "Second"
    assert Map.keys(dismissed["prompts"]) == [only["action"]["promptId"]]

    assert Enum.map(dismissed["attentionItems"], & &1["sourceUrl"]) == [
             "https://linear.app/team/issue/First"
           ]

    assert {:ok, %{"snapshot" => ^dismissed}} = Recommendations.get(user, %{}, workspace["id"])

    # The next run offers the Router only the other item.
    DraftLLM.mode(:normal)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    {messages, [], _} = List.last(DraftLLM.requests())
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    assert Enum.map(candidates, & &1["title"]) == ["First"]

    # Marking an item as handled hides it across reads without marking it as negative feedback.
    first = Enum.find(links, &(&1["href"] == "https://linear.app/team/issue/First"))

    assert {:ok, %{"state" => "fresh", "snapshot" => handled_snapshot}} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               first["sourceId"],
               first["href"],
               reason: "handled"
             )

    assert handled_snapshot["cards"] == []

    assert {:ok, %{"snapshot" => ^handled_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert Recommendations.dismissed?(profile, second["sourceId"], second["href"])
    assert Recommendations.dismissed_as_negative?(profile, second["sourceId"], second["href"])
    assert Recommendations.dismissed?(profile, first["sourceId"], first["href"])
    refute Recommendations.dismissed_as_negative?(profile, first["sourceId"], first["href"])

    # A handled container URL (e.g. a Linear issue or Lark chat) stays hidden while
    # unchanged, then re-surfaces when a newer version arrives after handled_at.
    # An explicitly dismissed item stays hidden even after updates.
    SystemsClock.advance(:timer.minutes(2))

    member_response([
      %{
        "id" => "First",
        "title" => "First — new blocker comment",
        "url" => "https://linear.app/team/issue/First",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      },
      %{
        "id" => "Second",
        "title" => "Second — updated too",
        "url" => "https://linear.app/team/issue/Second",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    DraftLLM.mode(:normal)
    {:ok, %{run: resurface_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => resurface_run["id"]}})

    assert {:ok, %{run: %{status: "published"}}} =
             Recommendations.run_context(resurface_run["id"])

    {resurface_messages, [], _} = List.last(DraftLLM.requests())
    resurface_candidates = Jason.decode!(List.last(resurface_messages).content)["candidates"]
    assert Enum.map(resurface_candidates, & &1["title"]) == ["First — new blocker comment"]

    assert {:ok, %{"state" => "fresh", "snapshot" => resurfaced_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert Enum.map(resurfaced_snapshot["attentionItems"], & &1["sourceUrl"]) == [
             "https://linear.app/team/issue/First"
           ]

    # Over 200 handled items must not evict an explicit dismissal.
    # Keep Handled-1 and the boundary-crossing Handled-200..205 on `Recommendations.dismiss/6`
    # and bulk-seed Handled-2..199 from Handled-1's persisted entry shape.
    assert {:ok, _} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               first["sourceId"],
               "https://linear.app/team/issue/Handled-1",
               reason: "handled"
             )

    dismissal_key = fn source_id, url ->
      :crypto.hash(:sha256, [source_id, 0, url]) |> Base.url_encode64(padding: false)
    end

    profile_row =
      Comma.Repo.get_by!(Comma.Data.RecommendationProfile,
        workspace_id: workspace["id"],
        user_id: user["id"]
      )

    handled_entry =
      Map.fetch!(
        profile_row.dismissed_items,
        dismissal_key.(first["sourceId"], "https://linear.app/team/issue/Handled-1")
      )

    seeded_dismissals =
      Enum.reduce(2..199, profile_row.dismissed_items, fn idx, acc ->
        key = dismissal_key.(first["sourceId"], "https://linear.app/team/issue/Handled-#{idx}")
        Map.put(acc, key, handled_entry)
      end)

    profile_row
    |> Ecto.Changeset.change(dismissed_items: seeded_dismissals)
    |> Comma.Repo.update!()

    for idx <- 200..205 do
      assert {:ok, _} =
               Recommendations.dismiss(
                 user,
                 %{},
                 workspace["id"],
                 first["sourceId"],
                 "https://linear.app/team/issue/Handled-#{idx}",
                 reason: "handled"
               )
    end

    {:ok, profile_after_burst} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert Recommendations.dismissed?(profile_after_burst, second["sourceId"], second["href"])

    assert Recommendations.dismissed_as_negative?(
             profile_after_burst,
             second["sourceId"],
             second["href"]
           )
  end

  test "an in-flight run started before handled cannot resurrect the handled card on publish" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "First",
        "title" => "First",
        "url" => "https://linear.app/team/issue/First",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      },
      %{
        "id" => "Second",
        "title" => "Second",
        "url" => "https://linear.app/team/issue/Second",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: first_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run["id"]}})

    assert {:ok, %{"snapshot" => initial}} = Recommendations.get(user, %{}, workspace["id"])
    source_id = hd(initial["attentionItems"])["sourceId"]

    # Start a new run, record its evidence while First is still unhandled, then
    # mark First handled BEFORE publish/3 commits the already-built snapshot.
    SystemsClock.advance(:timer.minutes(2))
    {:ok, %{run: inflight_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    {:ok, %{profile: profile, run: run_struct}} = Recommendations.run_context(inflight_run["id"])

    assert {:ok, _} =
             Recommendations.record_evidence(
               inflight_run["id"],
               %{
                 source_id => [
                   "https://linear.app/team/issue/First",
                   "https://linear.app/team/issue/Second"
                 ]
               },
               profile.published_member_subjects,
               []
             )

    SystemsClock.advance(500)

    assert {:ok, _} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               source_id,
               "https://linear.app/team/issue/First",
               reason: "handled"
             )

    SystemsClock.advance(500)

    inflight_snapshot =
      initial
      |> Map.put("generation", run_struct.generation)
      |> Map.put("generatedAt", SystemsClock.system_time(:millisecond))

    assert {:ok, {:published, after_publish}} =
             Recommendations.publish(inflight_run["id"], inflight_snapshot, %{})

    assert Enum.map(after_publish["snapshot"]["attentionItems"], & &1["sourceUrl"]) == [
             "https://linear.app/team/issue/Second"
           ]
  end

  test "a handled Slack message stays hidden even when later neighbor messages change its context" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]
    handled_url = "https://team.slack.com/archives/C123/p100"
    open_url = "https://team.slack.com/archives/C123/p300"

    slack_state = fn text, next_text ->
      %{
        workspace: workspace,
        account: account,
        mentions: [
          %{
            "text" => text,
            "next" => %{"text" => next_text, "ts" => "101"},
            "user" => "U999",
            "ts" => "100.000100",
            "channel" => %{"id" => "C123", "name" => "general"},
            "permalink" => handled_url
          },
          %{
            "text" => "<@UCOMMALOCAL> review deployment checklist",
            "user" => "U998",
            "ts" => "300.000100",
            "channel" => %{"id" => "C123", "name" => "general"},
            "permalink" => open_url
          }
        ]
      }
    end

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      slack_state.("<@UCOMMALOCAL> confirm PR merge", "Initial context")
    )

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    {:ok, %{run: first_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run["id"]}})

    handled_at_ms = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               account,
               handled_url,
               reason: "handled"
             )

    # A later bot reply or neighbor message refreshes stored Slack context in place
    # without bumping MemberSourceItem.changed_at, and the handled card stays hidden.
    SystemsClock.advance(:timer.minutes(2))

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      slack_state.("<@UCOMMALOCAL> confirm PR merge", "Comma bot posted reply in #general")
    )

    DraftLLM.mode(:normal)
    {:ok, %{run: second_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(second_run["id"])

    [updated_item] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.url == ^handled_url
        )
      )

    assert updated_item.context["text"] =~ "Comma bot posted reply"
    assert DateTime.to_unix(updated_item.changed_at, :millisecond) <= handled_at_ms

    {messages, [], _} = List.last(DraftLLM.requests())
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    refute Enum.any?(candidates, &(&1["url"] == handled_url))
    assert Enum.any?(candidates, &(&1["url"] == open_url))

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    refute Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == handled_url))
    assert Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == open_url))

    # Even when a later message edit bumps MemberSourceItem.changed_at past handled_at,
    # the handled Slack permalink must still stay hidden.
    SystemsClock.advance(:timer.minutes(2))

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      slack_state.(
        "<@UCOMMALOCAL> confirm PR merge (edited)",
        "Comma bot posted reply in #general"
      )
    )

    {:ok, %{run: third_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => third_run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(third_run["id"])

    [edited_item] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.url == ^handled_url
        )
      )

    assert DateTime.to_unix(edited_item.changed_at, :millisecond) > handled_at_ms

    {messages, [], _} = List.last(DraftLLM.requests())
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    refute Enum.any?(candidates, &(&1["url"] == handled_url))
    assert Enum.any?(candidates, &(&1["url"] == open_url))

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    refute Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == handled_url))
    assert Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == open_url))
  end

  test "matters the member adds lead the briefing until they remove them" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end)
    )

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})

    assert {:error, :invalid_routine_item_title} =
             Recommendations.add_item(user, %{}, workspace["id"], %{"title" => "  "})

    assert {:error, :invalid_routine_item_url} =
             Recommendations.add_item(user, %{}, workspace["id"], %{
               "title" => "Call Wei",
               "url" => "not a link"
             })

    assert {:ok, %{"item" => linked}} =
             Recommendations.add_item(user, %{}, workspace["id"], %{
               "title" => "Review the PLM library\nwith Wei",
               "detail" => "Today 16:00, private chat",
               "url" => "https://example.feishu.cn/messenger/1"
             })

    assert linked["title"] == "Review the PLM library with Wei"

    for title <- ["Open Kingdee for Xiao", "Send the quote", "Book the room"] do
      assert {:ok, _} = Recommendations.add_item(user, %{}, workspace["id"], %{"title" => title})
    end

    assert {:error, :routine_added_items_full} =
             Recommendations.add_item(user, %{}, workspace["id"], %{"title" => "One more"})

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert :ok = Comma.RecommendationContract.validate(snapshot)
    [added, generated] = snapshot["cards"]
    assert added["id"] == "routine-added"
    assert length(generated["items"]) == 2

    assert [
             %{"parts" => [%{"kind" => "markdown", "text" => "Book the room"}]},
             _,
             _,
             %{
               "parts" => [
                 %{
                   "kind" => "inline-link",
                   "link" => %{
                     "label" => "Review the PLM library with Wei",
                     "sourceId" => "comma-added",
                     "href" => href
                   }
                 },
                 %{"kind" => "markdown", "text" => " · Today 16:00, private chat"}
               ],
               "action" => %{"type" => "send_to_comma", "requiresConfirmation" => true}
             }
           ] = added["items"]

    # "Don't remind me" on the linked row removes the matter itself.
    assert {:ok, %{"snapshot" => after_dismissal}} =
             Recommendations.dismiss(user, %{}, workspace["id"], "comma-added", href)

    assert length(hd(after_dismissal["cards"])["items"]) == 3
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert profile.dismissed_items == %{}

    for item <- Recommendations.added_items(profile) do
      assert {:ok, _} = Recommendations.remove_added(user, %{}, workspace["id"], item["id"])
    end

    assert {:ok, %{"snapshot" => %{"cards" => [^generated]}}} =
             Recommendations.get(user, %{}, workspace["id"])
  end

  test "an added card keeps a full briefing within the bounds clients read" do
    {user, workspace, profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end)
    )

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    {:ok, %{"snapshot" => published}} = Recommendations.get(user, %{}, workspace["id"])
    [card] = published["cards"]

    # Six full cards: the most a briefing holds.
    full =
      Map.put(
        published,
        "cards",
        for(
          n <- 1..6,
          do: %{card | "id" => "card-#{n}", "items" => List.duplicate(hd(card["items"]), 3)}
        )
      )

    Repo.update_all(from(p in Comma.Data.RecommendationProfile, where: p.id == ^profile.id),
      set: [snapshot: full]
    )

    for title <- ["Call Wei", "Open Kingdee for Xiao", "Send the quote", "Book the room"] do
      assert {:ok, _} = Recommendations.add_item(user, %{}, workspace["id"], %{"title" => title})
    end

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert :ok = Comma.RecommendationContract.validate(snapshot)
    assert ["routine-added" | rest] = Enum.map(snapshot["cards"], & &1["id"])
    assert length(rest) == 5
    # All four added matters stay; the briefing's own rows give way.
    [added | generated] = snapshot["cards"]
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert Enum.map(added["items"], & &1["id"]) ==
             Enum.map(Recommendations.added_items(profile), &("added-" <> &1["id"]))

    assert length(added["items"]) == 4
    assert Enum.sum(Enum.map(generated, &length(&1["items"]))) == 14
  end

  test "an unusable Router answer fails the run and keeps the last briefing" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "release",
        "title" => "Release checks",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    {:ok, %{"snapshot" => previous}} = Recommendations.get(user, %{}, workspace["id"])

    # Returned rows that all fail validation, then a failed provider call.
    for mode <- [:unknown_rows, :failed] do
      DraftLLM.mode(mode)
      {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
      assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
      assert {:ok, %{run: %{status: "failed"}}} = Recommendations.run_context(run["id"])

      assert {:ok, %{"state" => "stale", "snapshot" => ^previous}} =
               Recommendations.get(user, %{}, workspace["id"])
    end
  end

  test "the Router can decide that no candidate is work" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "none",
        "title" => "No work",
        "url" => "https://linear.app/team/issue/none",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [_request] = DraftLLM.requests()

    assert {:ok, %{"state" => "fresh", "snapshot" => %{"cards" => []}}} =
             Recommendations.get(user, %{}, workspace["id"])
  end

  test "member empty results skip the model and mode changes supersede queued work" do
    {user, workspace, profile, _token, _connection} = member_fixture!()
    member_response([])
    assert :ok = RecommendationRuntime.reconcile_profile(profile.id)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)

    {:ok, %{run: run}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1_789_738_000)

    {:ok, %{run: duplicate}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1_789_738_000)

    assert duplicate["id"] == run["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert DraftLLM.requests() == []

    assert {:ok, %{"snapshot" => %{"cards" => []}}} =
             Recommendations.get(user, %{}, workspace["id"])

    {:ok, %{run: queued}} = Recommendations.request_refresh(user, %{}, workspace["id"])

    # Legacy generic mode requests coerce to member; turning sources off still
    # supersedes queued work and hides the snapshot while keeping the schedule.
    assert {:ok, coerced} =
             Recommendations.set_relevance_mode(user, %{}, workspace["id"], "generic")

    assert coerced.relevance_mode == "member"

    assert {:ok, _} =
             Recommendations.update_settings(user, %{}, workspace["id"], %{
               "autoEnableNewSources" => profile.auto_enable_new_sources,
               "schedule" => %{
                 "enabled" => profile.schedule_enabled,
                 "hour" => profile.schedule_hour,
                 "minute" => profile.schedule_minute,
                 "timezone" => profile.timezone
               },
               "sources" =>
                 Enum.map(
                   profile.sources,
                   &%{"connectionId" => &1["connectionId"], "enabled" => false}
                 )
             })

    changed = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)
    assert changed.schedule_hour == profile.schedule_hour
    assert changed.timezone == profile.timezone
    assert changed.snapshot == nil
    assert {:ok, %{run: %{status: "superseded"}}} = Recommendations.run_context(queued["id"])
  end

  test "a lost source collection resumes and schedules its successor without replacing live work" do
    {user, workspace, _profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    args = %{"group_id" => workspace["default_group_id"], "user_id" => user["id"]}
    worker = "CommaWeb.MemberSourceIngest"
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(user, %{}, args["group_id"])

    query = from(j in Oban.Job, where: j.worker == ^worker and j.args == ^args)
    job = Comma.Repo.one!(query)

    Comma.Repo.update_all(query,
      set: [
        queue: "proactive_recovery",
        state: "executing",
        attempt: 3,
        max_attempts: 3,
        attempted_at: DateTime.add(SystemsClock.utc_now(), -481, :second)
      ]
    )

    # Home entry joins the orphan until the recovery owner releases it.
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(user, %{}, args["group_id"])
    assert Comma.Repo.one!(query).id == job.id

    live =
      %Oban.Job{
        worker: "CommaWeb.ProactiveCheck",
        queue: "comma_external",
        args: %{"profile_id" => SystemsRuntime.Proc.uuid()},
        state: "executing",
        attempted_at: SystemsClock.utc_now(),
        attempt: 1,
        max_attempts: 3
      }
      |> Comma.Repo.insert!()

    assert {1, [%{id: id, max_attempts: 4}]} =
             Comma.ObanPlugins.OperationLifeline.rescue_recommendation_jobs(
               Oban.config(Comma.Oban),
               1
             )

    assert id == job.id
    assert Comma.Repo.get!(Oban.Job, live.id).state == "executing"
    # Oban computes schedule_in from the real wall clock.
    before_drain = DateTime.utc_now()
    assert %{success: 1, failure: 0} = Oban.drain_queue(Comma.Oban, queue: :proactive_recovery)
    after_drain = DateTime.utc_now()
    assert Comma.Repo.get!(Oban.Job, job.id).state == "completed"

    assert [successor] =
             all_enqueued(worker: CommaWeb.MemberSourceIngest, args: args)

    assert successor.state == "scheduled"
    # Scheduled 900 s after the moment the drain completed the job.
    assert DateTime.diff(successor.scheduled_at, before_drain, :microsecond) >= 900_000_000
    assert DateTime.diff(successor.scheduled_at, after_drain, :microsecond) <= 900_000_000
  end

  test "an unclear notice does not hold back the review request that arrived with it" do
    f = withdrawal_fixture!()
    f.collect.([])

    notice = %{
      "text" => "<@UCOMMALOCAL> the deploy status changed",
      "user" => "U777",
      "ts" => "800",
      "channel" => %{"id" => "D800", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D800/p800"
    }

    review = %{
      notice
      | "text" => "<@UCOMMALOCAL> can you review the notes this week?",
        "ts" => "810",
        "channel" => %{"id" => "D810", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D810/p810"
    }

    f.collect.([notice, review])

    # One check reaches the Router with the request the owner must act on.
    # The unclear notice keeps waiting for a later judgment.
    assert :ok = f.check.()
    assert [%{"agent_input" => %{content: text}}] = f.router_inputs.()
    assert text =~ "p810"
    assert f.pending.() == ["https://team.slack.com/archives/D800/p800"]
  end

  test "the Router reads a handed-over matter that no Routine briefing names yet" do
    f = withdrawal_fixture!()

    review = %{
      "text" => "<@UCOMMALOCAL> can you review the notes this week?",
      "user" => "U777",
      "ts" => "820",
      "channel" => %{"id" => "D820", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D820/p820"
    }

    f.collect.([review])
    assert :ok = f.check.()
    assert [%{"agent_input" => %{content: handoff}}] = f.router_inputs.()
    [_, evidence] = String.split(handoff, "\n", parts: 2)
    handoff = Jason.decode!(evidence)

    {:ok, agent} = SalixAgent.Control.get(f.workspace["router_agent_id"])

    ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: agent["router_session_id"],
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: f.workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => f.user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    assert {:ok, %{"sources" => sources}} = CommaWeb.Proactive.state(%{}, ctx)
    assert %{"read" => read} = Enum.find(sources, &((&1["source_url"] || "") =~ "p820"))

    # The handoff names the source the Router must read before it decides.
    # That read returns the pooled evidence the check judged.
    assert {:ok, item} = CommaWeb.ProactiveRoutine.read(read["arguments"], ctx)
    assert item["url"] == "https://team.slack.com/archives/D820/p820"
    assert item["body"] =~ "review the notes"

    # The Router's decision names the same matter the check handed over.
    assert :ok = CommaWeb.ProactiveRoutine.validate_reference(handoff, item)
  end

  test "a notification on the owner's merged pull request settles in the briefing instead of staying unclear" do
    {user, workspace, profile, _token} = generation_fixture!()
    connect_github!(user, workspace)
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    source = Enum.find(profile.sources, &(&1["appId"] == "github"))
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    member_github_http!(%{notifications: []})
    group = workspace["default_group_id"]

    collect = fn ->
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    end

    url = "https://github.com/AFK-surf/Cue/pull/2718"
    item = fn -> Comma.Repo.one!(from(i in Comma.Data.MemberSourceItem, where: i.url == ^url)) end

    # The first collection is the baseline. GitHub then notifies the author
    # about activity on a pull request that is already merged, so the open
    # pull request read no longer returns it.
    collect.()

    SystemsRuntime.put_env(:comma_web, :member_github_test, %{
      notifications: [
        %{
          "id" => "thread-2718",
          "reason" => "author",
          "updated_at" => DateTime.to_iso8601(SystemsClock.utc_now()),
          "subject" => %{
            "type" => "PullRequest",
            "title" =>
              "fix(release): restart salix_store when a migration leaves it without a Repo",
            "url" => "https://api.github.com/repos/AFK-surf/Cue/pulls/2718",
            "latest_comment_url" => "https://api.github.com/repos/AFK-surf/Cue/issues/comments/9"
          },
          "repository" => %{
            "full_name" => "AFK-surf/Cue",
            "html_url" => "https://github.com/AFK-surf/Cue"
          }
        }
      ],
      subjects: %{
        "AFK-surf/Cue#2718" => %{
          "state" => "MERGED",
          "comments" => %{
            "nodes" => [
              %{
                "author" => %{"login" => "github-actions"},
                "body" => "Deployed to staging.",
                "createdAt" => DateTime.to_iso8601(SystemsClock.utc_now())
              }
            ]
          }
        }
      }
    })

    collect.()
    assert %{baseline: false, attention: nil, relationship: "notified_you"} = item.()

    # The judge sees that the work is resolved and keeps it for the briefing;
    # nothing reaches the Router and nothing waits for another judgment.
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert [{messages, [], _opts}] = DraftLLM.requests()
    [candidate] = Jason.decode!(List.last(messages).content)["candidates"]
    assert candidate["context"]["text"] =~ "state: merged"
    assert candidate["context"]["text"] =~ "Deployed to staging."
    assert %{attention: %{"outcome" => "quiet", "decision" => "briefing"}} = item.()
    assert Comma.MemberSourceItems.pending(profile.id, 24) == []
  end

  test "a credit refusal keeps arrived work pending until a later collection can judge it" do
    f = withdrawal_fixture!()
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    f.collect.([])
    f.collect.([f.approval.("900")])
    pending = f.pending.()
    assert pending != []

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, UnavailableBilling)
    assert {:error, {:billing_unavailable, "fee_control_error"}} = f.check.()
    assert f.pending.() == pending

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    # The refusal names whose check it was, so an operator finds the owner.
    # Oban runs each job in a new process; the collection above set its own IDs here.
    Logger.reset_metadata()

    log =
      ExUnit.CaptureLog.capture_log([metadata: [:user_id, :workspace_id]], fn ->
        assert {:cancel, :insufficient_credits} = f.check.()
      end)

    assert log =~ "proactive_check failed reason=:insufficient_credits"
    assert log =~ "user_id=#{f.user["id"]}"
    assert log =~ "workspace_id=#{f.workspace["id"]}"
    assert f.pending.() == pending
    assert f.router_inputs.() == []
    assert DraftLLM.requests() == []

    restore_env(:salix_agent, :llm_metering_mod, previous)
    assert :ok = f.check.()
    assert f.pending.() == []
    assert length(f.router_inputs.()) == 1
  end

  test "the daily portrait lands in the Router's user memory and the check reads it" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))

    own =
      for ts <- ["300", "301"],
          do: %{
            "text" => "Renewed the patrol token",
            "user" => "UCOMMALOCAL",
            "ts" => ts,
            "channel" => %{"id" => "C9", "name" => "alerts"},
            "permalink" => "https://team.slack.com/archives/C9/p#{ts}"
          }

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      own: own
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    agent = workspace["router_agent_id"]

    # What the Router or the owner already wrote stays.
    {:ok, event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/user.md",
        "- Lives in Shanghai.\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "seed", %{}, [event],
        storage_authorized: true
      )

    # The write is stored in the Router's workspace, which needs credits.
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-test:#{workspace["id"]}",
        source_event_id: "portrait-test:#{workspace["id"]}",
        idempotency_key: "portrait-test:#{workspace["id"]}"
      })

    assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})
    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")

    assert note =~ "- Lives in Shanghai."
    assert note =~ ~r/renews the patrol token · \d{4}-\d{2}-\d{2}/
    refute note =~ "payroll"

    assert [
             %{"text" => "About you · duty: renews the patrol token · " <> _},
             %{"text" => "Lives in Shanghai."}
           ] =
             CommaWeb.MemberPortrait.statements(Map.put(workspace, "router_agent_id", agent))
  end

  test "daily portrait refresh reads filtered personalSignals from real pool rows and isolates Slack and Web Radar" do
    {user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    outlook_source = %{
      "appId" => "outlook",
      "appName" => "Outlook",
      "toolkit" => "outlook",
      "kind" => "composio",
      "connectionId" => "conn-outlook-personal",
      "label" => "Outlook",
      "enabled" => true
    }

    gmail_source = %{
      "appId" => "gmail",
      "appName" => "Gmail",
      "toolkit" => "gmail",
      "kind" => "composio",
      "connectionId" => "conn-gmail-personal",
      "label" => "Gmail",
      "enabled" => true
    }

    {:ok, profile} =
      Recommendations.reconcile_discovered_sources(profile.id, [outlook_source, gmail_source])

    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    outlook_id = "conn-outlook-personal"
    gmail_id = "conn-gmail-personal"
    now = SystemsClock.utc_now()

    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            outlook_id => %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "subject" => %{"email" => "kai@example.com"},
              "bound" => %{"truncated" => false},
              "items" => [
                %{
                  "item_key" => "mail:steam-wishlist",
                  "toolkit" => "outlook",
                  "app" => "Outlook",
                  "url" => "https://outlook.office.com/mail/inbox/id/steam-wishlist",
                  "title" => "Steam Wishlist Sale",
                  "excerpt" => "Steam Wishlist Sale",
                  "context" => %{
                    "text" => "Hollow Knight historical low -60% and Hades II on sale."
                  },
                  "relationship" => "your_recent_inbox_and_upcoming_events",
                  "facts" => %{"messageTimestamp" => "2026-11-27T02:15:00Z"},
                  "provider_ids" => %{"messageId" => "m-steam-1"}
                },
                %{
                  "item_key" => "cal:legal-1on1",
                  "toolkit" => "outlook",
                  "app" => "Outlook",
                  "url" => "https://outlook.office.com/calendar/item/cal-legal-1",
                  "title" => "1:1 with Legal",
                  "excerpt" => "1:1 with Legal",
                  "context" => %{"text" => "Quarterly contract review"},
                  "relationship" => "your_recent_inbox_and_upcoming_events",
                  "facts" => %{"start" => "2026-11-27T04:00:00Z", "attendeeCount" => 1},
                  "provider_ids" => %{"eventId" => "ev-legal-1"}
                }
              ]
            },
            gmail_id => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "subject" => %{"email" => "kai@example.com"},
              "bound" => %{"truncated" => false},
              "items" => [
                %{
                  "item_key" => "mail:steam-guard-otp",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => "https://mail.google.com/mail/u/0/#inbox/steam-guard",
                  "title" => "Steam Guard",
                  "excerpt" => "Steam Guard",
                  "context" => %{"text" => "Your verification code is 849201 to sign in."},
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{"messageTimestamp" => "2026-11-27T02:20:00Z"},
                  "provider_ids" => %{"messageId" => "m-otp-1"}
                }
              ]
            }
          },
          failed: %{}
        },
        [outlook_id, gmail_id],
        now
      )

    # DB-backed personal_signals/1 reads real context["text"] and excludes calendar + body OTPs.
    signals = CommaWeb.MemberPortrait.personal_signals(profile)
    assert [single] = signals
    assert single["title"] == "Steam Wishlist Sale"
    assert single["excerpt"] =~ "Hollow Knight historical low"
    refute Enum.any?(signals, &(&1["title"] =~ "Legal" or &1["title"] =~ "Steam Guard"))

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(now, 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-interest-e2e:#{workspace["id"]}",
        source_event_id: "portrait-interest-e2e:#{workspace["id"]}",
        idempotency_key: "portrait-interest-e2e:#{workspace["id"]}"
      })

    assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})
    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
    assert note =~ "About you · interest: follows Steam indie wishlist discounts"
    assert note =~ "term:Steam"
    assert note =~ "term:Hollow Knight"
    refute note =~ "term:sale"

    statements = CommaWeb.MemberPortrait.statements(Map.put(workspace, "router_agent_id", agent))
    targets = CommaWeb.MemberPortrait.targets(statements)

    assert targets["work_terms"] == []
    assert targets["terms"] == ["Steam", "Hollow Knight"]

    hourly_window = ~U[2026-11-27 03:05:00Z]

    assert %{"memberTargets" => %{"terms" => ["Steam", "Hollow Knight"]}} =
             CommaWeb.MemberPortrait.with_targets(%{"appId" => "gmail"}, targets, hourly_window)

    refute Map.has_key?(
             CommaWeb.MemberPortrait.with_targets(%{"appId" => "slack"}, targets, hourly_window),
             "memberTargets"
           )
  end

  test "portrait refresh preserves prior note on truncated (final and 4-tuple assistant) or malformed model output" do
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    profile = profile |> Ecto.Changeset.change(sources: []) |> Comma.Repo.update!()

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 500,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-mini:#{workspace["id"]}",
        source_event_id: "portrait-mini:#{workspace["id"]}",
        idempotency_key: "portrait-mini:#{workspace["id"]}"
      })

    seed_note =
      "- Keep.\n\n<!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->\n- About you · duty: Prior duty · 2026-12-10\n<!-- /comma:portrait -->\n"

    {:ok, ev} =
      SalixAgent.AgentWorkspace.prepare_write(agent, "/memory/semantic/user.md", seed_note)

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "pmini:seed", %{}, [ev],
        storage_authorized: true
      )

    for reply <- [
          {:final, Jason.encode!(%{"entries" => []}), %{"stop_reason" => "length"}, %{}},
          {:assistant, Jason.encode!(%{"entries" => []}), [], %{"stop_reason" => "max_tokens"}}
        ] do
      DraftLLM.mode({:custom, fn _msgs, _opts -> reply end})

      assert {:error, :model_response_truncated} =
               perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

      assert {:ok, ^seed_note} =
               SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
    end

    DraftLLM.mode(
      {:custom, fn _msgs, _opts -> {:final, Jason.encode!(%{"entries" => [%{}]})} end}
    )

    assert {:error, :invalid_portrait} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert {:ok, ^seed_note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
  end

  test "the daily glossary adds names the owner's material shows and keeps the Router's lines" do
    {_user, workspace, _profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    for {path, body} <- [
          {"/memory/semantic/people.md", "- Heyang Zhou: colleague, everyone calls him 鹤洋\n"},
          {"/memory/semantic/glossary.md", "- 陶伟 → zanwei\n"}
        ] do
      {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent, path, body)

      {:ok, _} =
        SalixAgent.AgentActor.commit_workspace_operation(agent, "seed:" <> path, %{}, [event],
          storage_authorized: true
        )
    end

    # The write is stored in the Router's workspace, which needs credits.
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "glossary-test:#{workspace["id"]}",
        source_event_id: "glossary-test:#{workspace["id"]}",
        idempotency_key: "glossary-test:#{workspace["id"]}"
      })

    args = %{"workspace_id" => workspace["id"], "date" => "2026-11-10"}
    assert :ok = perform_job(CommaWeb.MemberGlossary, args)
    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/glossary.md")

    # The ASR gets the name; only the Router's line corrects text.
    assert "Heyang Zhou" in Salix.Bindings.MeetingGlossary.terms(note)
    assert Salix.Bindings.MeetingGlossary.parse(note) == [{"陶伟", "zanwei"}]
    refute note =~ "Invented Person"
    assert [_] = Regex.scan(~r/zanwei/, note)

    # Nothing new the next day: no model, no write.
    asked = length(DraftLLM.requests())
    SystemsClock.advance(86_400_000)
    assert :ok = perform_job(CommaWeb.MemberGlossary, %{args | "date" => "2026-11-11"})
    assert length(DraftLLM.requests()) == asked
    assert {:ok, ^note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/glossary.md")
  end

  test "portrait and glossary check storage authorization before LLM and periodic workers dedupe cancelled jobs" do
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    # Seed new glossary material so MemberGlossary would otherwise call the model.
    {:ok, people_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/people.md",
        "- Heyang Zhou: colleague\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "seed:people", %{}, [people_event],
        storage_authorized: true
      )

    # Revoke any bootstrap credit grants so real BillingCore storage authorization sees 0 credits.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE credit_grants SET status = 'revoked', updated_at = now() WHERE billing_account_id = $1",
      [workspace["billing_account_id"]]
    )

    asked_before = length(DraftLLM.requests())

    # Zero storage credits: both Portrait and Glossary cancel before making any LLM call.
    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             perform_job(CommaWeb.MemberGlossary, %{
               "workspace_id" => workspace["id"],
               "date" => "2026-11-10"
             })

    assert length(DraftLLM.requests()) == asked_before

    # Transient billing infrastructure error retries instead of cancelling.
    prev_storage_mod = SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod)

    on_exit(fn ->
      restore_env(:salix_agent, :storage_authorization_mod, prev_storage_mod)
    end)

    defmodule TransientStorageAuth do
      @behaviour SalixAgent.StorageAuthorization

      @impl true
      def authorize_write(_attrs),
        do: {:error, {:billing_unavailable, %{reason: "fee_control_error"}}}
    end

    SystemsRuntime.put_env(:salix_agent, :storage_authorization_mod, TransientStorageAuth)

    assert {:error, {:billing_unavailable, %{reason: "fee_control_error"}}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert length(DraftLLM.requests()) == asked_before

    # Commit-time storage authorization remains enforced if balance flips after preflight.
    start_supervised!(%{
      id: :toctou_storage_counter_agent,
      start: {Agent, :start_link, [fn -> 0 end, [name: :toctou_storage_counter_agent]]}
    })

    defmodule FlipAfterPreflightStorageAuth do
      @behaviour SalixAgent.StorageAuthorization

      @impl true
      def authorize_write(_attrs) do
        n =
          Agent.get_and_update(:toctou_storage_counter_agent, fn count -> {count, count + 1} end)

        if n == 0,
          do: :ok,
          else: {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}
      end
    end

    SystemsRuntime.put_env(
      :salix_agent,
      :storage_authorization_mod,
      FlipAfterPreflightStorageAuth
    )

    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert length(DraftLLM.requests()) == asked_before + 1

    assert {:error, :not_found} =
             SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")

    restore_env(:salix_agent, :storage_authorization_mod, prev_storage_mod)

    # Cancelled and discarded periodic jobs both deduplicate within their unique window
    # so 15-minute MemberSourceIngest ticks cannot re-enqueue a broken account 96x/day.
    now = SystemsClock.utc_now()

    for {worker, enqueue_fn} <- [
          {CommaWeb.MemberPortrait, fn -> CommaWeb.MemberPortrait.enqueue(profile) end},
          {CommaWeb.MemberGlossary, fn -> CommaWeb.MemberGlossary.enqueue(workspace["id"]) end},
          {CommaWeb.OpenThreads, fn -> CommaWeb.OpenThreads.enqueue(profile) end}
        ] do
      assert {:ok, %Oban.Job{id: job_id, conflict?: false}} = enqueue_fn.()

      {1, nil} =
        Comma.Repo.update_all(
          from(j in Oban.Job, where: j.id == ^job_id),
          set: [state: "cancelled", cancelled_at: now]
        )

      assert {:ok, %Oban.Job{id: ^job_id, conflict?: true}} = enqueue_fn.()

      {1, nil} =
        Comma.Repo.update_all(
          from(j in Oban.Job, where: j.id == ^job_id),
          set: [state: "discarded", discarded_at: now]
        )

      assert {:ok, %Oban.Job{id: ^job_id, conflict?: true}} = enqueue_fn.()
      assert worker.backoff(%Oban.Job{attempt: 1}) == 15 * 60
      assert worker.backoff(%Oban.Job{attempt: 2}) == 2 * 60 * 60
    end
  end

  test "periodic workers cancel permanent provider or Slack identity errors and bound snoozes" do
    {user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "periodic-retry-test:#{workspace["id"]}",
        source_event_id: "periodic-retry-test:#{workspace["id"]}",
        idempotency_key: "periodic-retry-test:#{workspace["id"]}"
      })

    {:ok, people_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/people.md",
        "- Heyang Zhou: colleague\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(
        agent,
        "seed:people:retry",
        %{},
        [
          people_event
        ],
        storage_authorized: true
      )

    # Temporary rate-limit snoozes within cap, then cancels once snoozes are exhausted.
    DraftLLM.mode({:error_meta, %{"status" => 429, "retry_after_ms" => 1_800_000}})

    assert {:snooze, 1_800} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id}, attempt: 1)

    assert {:cancel, {:provider_unavailable, "rate_limited", 1_800_000}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id}, attempt: 4)

    assert {:snooze, 1_800} =
             perform_job(
               CommaWeb.MemberGlossary,
               %{"workspace_id" => workspace["id"], "date" => "2026-11-10"},
               attempt: 1
             )

    # Permanent 401 and permanent_provider_error cancel immediately without burning retries.
    DraftLLM.mode({:error_meta, %{"status" => 401}})

    assert {:cancel, {:provider_unavailable, "http_401", nil}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id}, attempt: 1)

    DraftLLM.mode(:failed_judgment)

    assert {:cancel, {:model_error, "permanent_provider_error"}} =
             perform_job(
               CommaWeb.MemberGlossary,
               %{"workspace_id" => workspace["id"], "date" => "2026-11-10"},
               attempt: 1
             )

    # OpenThreads cancels permanent Slack identity/unsupported errors instead of retrying/discarding 96x/day.
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    {:ok, _} =
      profile
      |> Ecto.Changeset.change(
        sources: [
          %{
            "kind" => "managed_oauth",
            "appId" => "slack",
            "connectionId" => "missing-slack-connection",
            "enabled" => true
          }
        ]
      )
      |> Comma.Repo.update()

    assert {:cancel, :member_identity_unavailable} =
             perform_job(CommaWeb.OpenThreads, %{"profile_id" => profile.id}, attempt: 1)

    {:ok, _} =
      profile
      |> Ecto.Changeset.change(
        sources: [
          %{
            "kind" => "composio",
            "appId" => "slack",
            "connectionId" => "legacy-slack-connection",
            "enabled" => true
          }
        ]
      )
      |> Comma.Repo.update()

    assert {:cancel, :member_source_unsupported} =
             perform_job(CommaWeb.OpenThreads, %{"profile_id" => profile.id}, attempt: 1)
  end

  test "the daily glossary keeps the correction the owner made in a meeting Task" do
    {user, workspace, _profile, _token} = generation_fixture!()
    group = workspace["default_group_id"]
    agent = workspace["router_agent_id"]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "glossary-meeting-test:#{workspace["id"]}",
        source_event_id: "glossary-meeting-test:#{workspace["id"]}",
        idempotency_key: "glossary-meeting-test:#{workspace["id"]}"
      })

    {:ok, %{"task_id" => task}} =
      Comma.MeetingTasks.enter(user, %{}, group, %{
        "occurrence_id" => "occurrence-glossary01",
        "name" => "Standup",
        "started_at" => 1_790_000_000_000,
        "archive_date" => "2026-11-10"
      })

    # The recording instruction Comma sends under the owner's name, then the
    # owner's own reply.
    for {metadata, text} <- [
          {%{"message_type" => "meeting_recording"},
           "Process this saved meeting recording. Do not run Copilot."},
          {%{}, "赫洋 应该是 Heyang"}
        ] do
      {:ok, _} =
        SalixIM.ConversationServer.append_group_conversation_message(group, task, %{
          "actor_type" => "user",
          "user_id" => user["id"],
          "content" => text,
          "metadata" => metadata,
          "delivery_filter" => %{"participant_ids" => []}
        })
    end

    assert :ok =
             perform_job(CommaWeb.MemberGlossary, %{
               "workspace_id" => workspace["id"],
               "date" => "2026-11-10"
             })

    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/glossary.md")
    assert Salix.Bindings.MeetingGlossary.parse(note) == [{"赫洋", "Heyang"}]
    refute note =~ "Copilot"
    refute note =~ "鹤洋"
  end

  test "the daily open threads list what the owner promised in their own Slack messages" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    # Written an hour ago: evidence older than the retention would expire.
    sent = Integer.to_string(DateTime.to_unix(SystemsClock.utc_now()) - 3600)

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      own: [
        %{
          "text" => "I'll send Milo the patrol report tomorrow",
          "user" => "UCOMMALOCAL",
          "ts" => sent <> ".000100",
          "channel" => %{"id" => "C9", "name" => "alerts"},
          "permalink" => "https://team.slack.com/archives/C9/p" <> sent <> "000100"
        }
      ],
      replies: [
        %{"user" => "UCOMMALOCAL", "ts" => sent <> ".000100", "text" => "I'll send it"},
        %{"user" => "U999", "ts" => sent <> ".000200", "text" => "Thanks, no rush"}
      ]
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    assert :ok = perform_job(CommaWeb.OpenThreads, %{"profile_id" => profile.id})

    assert [
             %{
               kind: "promised",
               status: "open",
               summary: "Send Milo the patrol report",
               counterpart: "Milo",
               thread_key: thread_key
             }
           ] = Comma.OpenThreads.list(profile.id)

    assert thread_key == "slack:C9/" <> sent <> ".000100"

    # The model reads the thread's later messages too.
    assert Enum.any?(DraftLLM.requests(), fn {messages, _tools, _opts} ->
             List.last(messages).content =~ "Thanks, no rush"
           end)

    # Turning the source off deletes its threads with its items.
    {:ok, _} =
      Recommendations.update_settings(user, %{}, workspace["id"], %{
        "autoEnableNewSources" => profile.auto_enable_new_sources,
        "schedule" => %{
          "enabled" => profile.schedule_enabled,
          "hour" => profile.schedule_hour,
          "minute" => profile.schedule_minute,
          "timezone" => profile.timezone
        },
        "sources" =>
          Enum.map(profile.sources, &%{"connectionId" => &1["connectionId"], "enabled" => false})
      })

    assert Comma.OpenThreads.list(profile.id) == []
  end

  test "an open thread that cites a merged GitHub pull request settles during tracking" do
    {user, workspace, profile, _token} = generation_fixture!()
    connect_github!(user, workspace)
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    github = Enum.find(profile.sources, &(&1["appId"] == "github"))
    slack = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [github, slack])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    member_github_http!(%{
      notifications: [],
      repos: %{
        "AFK-surf/Cue/pulls/5432" => %{
          "html_url" => "https://github.com/AFK-surf/Cue/pull/5432",
          "title" => "fix(daily-brief): keep open work",
          "state" => "closed",
          "merged" => true,
          "draft" => false
        }
      }
    })

    now = SystemsClock.utc_now()

    assert {:ok, %{open: 2}} =
             Comma.OpenThreads.record(
               profile.id,
               slack["connectionId"],
               "slack",
               [
                 %{
                   "thread_key" => "slack:C9/1761984000.000100",
                   "kind" => "promised",
                   "status" => "open",
                   "summary" => "Ship https://github.com/AFK-surf/Cue/pull/5432",
                   "quote" => "I'll merge https://github.com/AFK-surf/Cue/pull/5432",
                   "url" => "https://team.slack.com/archives/C9/p1761984000000100",
                   "evidence_at" => now,
                   "checked_ts" => "1761984000.000100"
                 },
                 %{
                   "thread_key" => "slack:C9/1761984001.000200",
                   "kind" => "promised",
                   "status" => "open",
                   "summary" =>
                     "After https://github.com/AFK-surf/Cue/pull/5432 merges, deploy staging",
                   "quote" =>
                     "I'll deploy staging right after https://github.com/AFK-surf/Cue/pull/5432 merges",
                   "url" => "https://team.slack.com/archives/C9/p1761984001000200",
                   "evidence_at" => now,
                   "checked_ts" => "1761984001.000200"
                 }
               ]
             )

    by_key = Map.new(Comma.OpenThreads.list(profile.id), &{&1.thread_key, &1.id})
    ship_id = by_key["slack:C9/1761984000.000100"]
    deploy_id = by_key["slack:C9/1761984001.000200"]

    {read_ids, %{}, closed_ids} =
      CommaWeb.OpenThreads.track(workspace, profile, slack, slack["connectionId"])

    assert Enum.sort(read_ids) == Enum.sort([ship_id, deploy_id])
    assert closed_ids == [ship_id]
  end

  test "collection feeds the item pool and hands arrivals the owner must act on to the Router" do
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

    # One collection writes the pool and queues the proactive consumer when
    # items wait; the queued consumer then runs.
    collect = fn ->
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)

      if Comma.MemberSourceItems.pending?(profile.id) do
        assert_enqueued(worker: CommaWeb.ProactiveCheck, args: %{"profile_id" => profile.id})
        assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
      end
    end

    pool = fn ->
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id,
          order_by: i.url
        )
      )
    end

    router_inputs = fn ->
      {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      Enum.filter(messages, &is_map(&1["agent_input"]))
    end

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "username" => "rui",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # The first collection records the items the source already holds. Earlier
    # work stays in the Routine briefing and never interrupts the owner.
    collect.()
    assert DraftLLM.requests() == []
    assert router_inputs.() == []
    assert [%{baseline: true, attention: nil, excerpt: excerpt}] = pool.()
    assert excerpt =~ "review the plan"

    # A request without a deadline rates high. The owner personally must act, so
    # the Router receives it as evidence. Nothing has reached the owner yet.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [
        direct.("200", "<@UCOMMALOCAL> can you review the notes this week?")
      ])
    )

    collect.()
    assert [{messages, [], opts}] = DraftLLM.requests()
    assert opts["entrypoint"] == "comma_proactive"
    input = Jason.decode!(List.last(messages).content)
    assert [%{"relationship" => "direct_message_to_you"} = candidate] = input["candidates"]
    assert candidate["excerpt"] =~ "review the notes"
    # The model reads who sent the direct message.
    assert candidate["context"]["text"] =~ "sender: rui"

    assert [%{"agent_input" => %{content: text}} = message] = router_inputs.()
    assert message["metadata"]["proactive_automatic"] == true
    assert text =~ ~s("urgency":"high")
    assert text =~ "Want me to draft the reply?"
    assert text =~ "(https://team.slack.com/archives/D200/p200)"

    assert %{attention: %{"outcome" => "routed", "urgency" => "high"}} =
             Enum.find(pool.(), &(&1.url =~ "p200"))

    # Each new matter is screened in its own call, earliest due / reserve first:
    # both the reserve-eligible approval and the ordinary review route right away
    # in priority order without artificial spacing delays.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [
        direct.("400", "<@UCOMMALOCAL> please review the budget too"),
        direct.("300", "<@UCOMMALOCAL> can you approve the launch today?")
      ])
    )

    collect.()
    assert length(DraftLLM.requests()) == 3

    assert [_, %{"agent_input" => %{content: approval}}, %{"agent_input" => %{content: budget}}] =
             router_inputs.()

    assert approval =~ "approve the launch today"
    assert approval =~ ~s("decision":"interrupt")
    assert approval =~ "Comma's screening decided"
    assert budget =~ "review the budget too"

    assert %{attention: %{"outcome" => "routed", "decision" => "interrupt"}} =
             Enum.find(pool.(), &(&1.url =~ "p300"))

    assert %{attention: %{"outcome" => "routed", "decision" => "interrupt"}} =
             Enum.find(pool.(), &(&1.url =~ "p400"))

    ctx = %{
      agent_id: workspace["router_agent_id"],
      session_id: nil,
      tenant_id: workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    assert {:ok, %{"automatic_enabled" => true, "sources" => sources} = state} =
             CommaWeb.Proactive.state(%{}, ctx)

    for removed_key <-
          ~w(automatic_budget notification_budget reserve_budget code_budget prep_budget signal_budget agent_budget agent_code_budget) do
      refute Map.has_key?(state, removed_key)
    end

    key = fn text ->
      Enum.find_value(sources, &(&1["automatic"] and (&1["subject"] || "") =~ text and &1["key"]))
    end

    # Router notify records the decision idempotently across identical or retried request_ids.
    notify = %{
      "action" => "notify",
      "key" => key.("review the notes"),
      "request_id" => "decide-1"
    }

    assert {:ok, %{"decision" => %{"decision" => "notify", "decided_at" => decided_at}}} =
             CommaWeb.Proactive.act(notify, ctx)

    assert {:ok, %{"decision" => %{"decided_at" => ^decided_at}}} =
             CommaWeb.Proactive.act(notify, ctx)

    # A retry of the same decision under a new request_id is also idempotent.
    assert {:ok, %{"decision" => %{"decided_at" => ^decided_at}}} =
             CommaWeb.Proactive.act(%{notify | "request_id" => "decide-2"}, ctx)

    # Reserve notifications also succeed immediately.
    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "notify",
                 "key" => key.("approve the launch"),
                 "request_id" => "decide-3"
               },
               ctx
             )

    # The Router withholds a matter only for evidence the screening did not
    # have, and says so.
    assert {:ok,
            %{
              "state" => "quiet",
              "decision" => %{
                "decision" => "quiet",
                "reason" => "Already discussed"
              }
            }} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "quiet",
                 "key" => key.("review the notes"),
                 "request_id" => "decide-4",
                 "reason" => "Already discussed"
               },
               ctx
             )

    # Subsequent ordinary matters route immediately without a spacing window.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [
        direct.("500", "<@UCOMMALOCAL> can you review the slides this week?"),
        direct.("400", "<@UCOMMALOCAL> please review the budget too"),
        direct.("300", "<@UCOMMALOCAL> can you approve the launch today?")
      ])
    )

    inputs = length(router_inputs.())
    requests = length(DraftLLM.requests())
    collect.()
    assert length(DraftLLM.requests()) == requests + 1
    assert length(router_inputs.()) == inputs + 1

    assert %{
             attention: %{
               "outcome" => "routed",
               "pool" => "ordinary",
               "role" => "act"
             }
           } = Enum.find(pool.(), &(&1.url =~ "p500"))

    # Already-routed items are not judged again on the next collection.
    collect.()
    assert length(DraftLLM.requests()) == requests + 1
    refute Comma.MemberSourceItems.pending?(profile.id)

    # The owner's notebook in the Router's VFS shows what Comma decided and
    # why. The server renders it from the matters and the pool; no model
    # writes it. The Workspace has no Drive device: System Files shows it.
    agent = workspace["router_agent_id"]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "notebook-test:#{workspace["id"]}",
        source_event_id: "notebook-test:#{workspace["id"]}",
        idempotency_key: "notebook-test:#{workspace["id"]}"
      })

    # The notebook renders lazily on demand (zero ProactiveNotebook Oban jobs, zero VFS writes).
    refute_enqueued(worker: CommaWeb.ProactiveNotebook)

    assert {:ok, %{"content" => notebook}} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:error, :not_found} = SalixAgent.AgentWorkspace.entry(agent, "/Comma/Notebook.md")

    [needs_you, quiet] =
      notebook |> String.split(["## Needs you", "## Did not interrupt you"]) |> tl()

    assert needs_you =~ "approve the launch today"
    assert needs_you =~ "important"
    assert needs_you =~ "told you at"
    assert quiet =~ "review the notes"
    assert quiet =~ "stayed quiet at"
    assert quiet =~ "Already discussed"
    assert notebook =~ "Source: Slack — last read around"
    assert notebook =~ "Automatic messages are on."

    # Repeated on-demand reads are deterministic and the Router can point the owner to the notebook.
    assert {:ok, %{"hash" => hash_1}} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:ok, %{"hash" => ^hash_1}} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:ok, %{"notebook" => "/Comma/Notebook.md"}} =
             CommaWeb.Proactive.state(%{}, ctx)

    # Once another member joins, the owner's private notebook is hidden immediately.
    {:ok, member} =
      Comma.Accounts.create_user(%{
        "email" => "notebook-member-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: workspace["id"],
      user_id: member["id"],
      role: "member",
      status: "active"
    })

    assert {:error, :not_found} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:ok, %{"notebook" => nil}} = CommaWeb.Proactive.state(%{}, ctx)

    # The scheduled Routine reads the same pool. Collection ran within its
    # interval, so the run makes no provider read and offers the pooled items.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :reads, SystemsRuntime.Proc.self())
    )

    assert :ok = RecommendationRuntime.reconcile_profile(profile.id)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)

    {:ok, %{run: run}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1_789_738_000)

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    refute_received {:slack_read, _path}
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    {messages, [], %{"entrypoint" => "comma_recommendation"}} = List.last(DraftLLM.requests())

    # Publishing a scheduled briefing updates the Routine projection silently:
    # it does not hand over to the Router or create a Home briefing matter.
    briefing_key = SalixIM.MailInteraction.key("routine", "briefing")

    assert Enum.filter(router_inputs.(), &(&1["metadata"]["mail_source"] == briefing_key)) == []

    {:ok, _, _home_ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)
    {:ok, conversation} = SalixIM.Conversations.get_group_conversation_record(group, home)
    refute Map.has_key?(SalixIM.MailInteraction.entries(conversation), briefing_key)

    assert Jason.decode!(List.last(messages).content)["candidates"]
           |> Enum.map(& &1["url"])
           |> Enum.sort() ==
             Enum.sort(
               Enum.map(pool.(), & &1.url) -- ["https://team.slack.com/archives/D200/p200"]
             )

    # Every collection schedules the next one; repeated runs keep one waiting job.
    assert [%{state: "scheduled"}] =
             Enum.filter(
               Comma.Repo.all(Oban.Job),
               &(&1.worker == "CommaWeb.MemberSourceIngest" and &1.state != "completed")
             )
  end

  test "mail that the next collection no longer returns never reaches the owner" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("300")])
    assert f.pending.() == ["https://team.slack.com/archives/D300/p300"]

    # The owner answered before the check: the next collection no longer
    # returns the request, so nothing is judged or sent.
    f.collect.([])
    assert :ok = f.check.()
    assert DraftLLM.requests() == []
    assert f.router_inputs.() == []
  end

  test "a source turned off loses its waiting items at once" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("400")])
    assert f.pending.() == ["https://team.slack.com/archives/D400/p400"]

    {:ok, _} =
      Recommendations.update_settings(f.user, %{}, f.workspace["id"], f.settings.(false))

    assert Comma.Repo.aggregate(Comma.Data.MemberSourceItem, :count) == 0
    assert :ok = f.check.()
    assert DraftLLM.requests() == []
    assert f.router_inputs.() == []
  end

  test "a provider read started before source disable cannot restore its items" do
    f = withdrawal_fixture!()
    state = SystemsRuntime.fetch_env!(:comma_web, :member_slack_test)

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.merge(state, %{hold: SystemsRuntime.Proc.self(), direct: [f.approval.("450")]})
    )

    collecting =
      SystemsRuntime.Task.async(fn ->
        CommaWeb.MemberSourceIngest.ingest(f.workspace, f.user["id"])
      end)

    settle_receive({:source_waiting, reader})
    {:ok, _} = Recommendations.update_settings(f.user, %{}, f.workspace["id"], f.settings.(false))
    SystemsRuntime.Proc.send(reader, :continue)
    assert {:ok, %{new: 0, changed: 0}} = settled_await(collecting)
    assert Comma.Repo.aggregate(Comma.Data.MemberSourceItem, :count) == 0
    assert Comma.Repo.aggregate(Comma.Data.MemberSourceState, :count) == 0
    assert :ok = f.check.()
    assert DraftLLM.requests() == []
    assert f.router_inputs.() == []
  end

  test "a reminder in another thread continues the earlier matter the owner was told about" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("470")])
    assert :ok = f.check.()
    assert [_first] = f.router_inputs.()

    reminder =
      f.approval.("480")
      |> Map.put("text", "Reminder: <@UCOMMALOCAL> can you approve the launch today?")

    f.collect.([reminder])
    assert :ok = f.check.()
    assert [_first, %{"agent_input" => %{content: handoff}}] = f.router_inputs.()

    # The Router sees the earlier matter with the handoff.
    assert handoff =~ ~s("continues")
    assert handoff =~ "approve the launch"

    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.workspace["default_group_id"])

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(
        f.workspace["default_group_id"],
        home["conversation_id"]
      )

    [later] =
      for {_key, value} <- SalixIM.MailInteraction.entries(conversation),
          value["source_url"] =~ "p480",
          do: value

    assert later["continues"]["subject"] =~ "approve the launch"
    assert later["assessment"]["cost"] != nil

    # The notebook shows the two together.
    notebook =
      CommaWeb.ProactiveNotebook.render(%{
        now: SystemsClock.system_time(:millisecond),
        locale: "en",
        timezone: "Etc/UTC",
        automatic: true,
        notifications: {:open, 5},
        urgent: {:open, 5},
        matters: Map.values(SalixIM.MailInteraction.entries(conversation)),
        monitors: [],
        sources: [],
        judged: [],
        briefing: nil,
        portrait: []
      })

    assert notebook =~ "continues: "
  end

  test "the screening reads the owner's notebook with each candidate" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    lunch = f.approval.("460") |> Map.put("text", "Lunch menu for Friday")
    f.collect.([lunch, f.approval.("470")])
    assert :ok = f.check.()

    # The Router stays quiet about the approval.
    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(group, home["conversation_id"])

    [key] = Map.keys(SalixIM.MailInteraction.entries(conversation))

    router_ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => f.user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{"action" => "quiet", "key" => key, "request_id" => "quiet-470"},
               router_ctx
             )

    assert {:ok, %{"content" => stored}} =
             Comma.SystemFiles.read(f.user, %{}, group, "/Comma/Notebook.md")

    assert [_, quiet] = String.split(stored, "## Did not interrupt you")
    assert quiet =~ "approve the launch"

    f.collect.([
      f.approval.("480") |> Map.put("text", "<@UCOMMALOCAL> the launch notes are ready")
    ])

    assert :ok = f.check.()

    {messages, _tools, _meta} = List.last(DraftLLM.requests())
    notebook = Jason.decode!(List.last(messages).content)["notebook"]

    # What comes up is there; what Comma did not interrupt the owner about is not.
    assert notebook =~ "Lunch menu"
    refute notebook =~ "Did not interrupt you"
    refute notebook =~ "approve the launch"

    # Once another member joins, the screening leaves the owner's notebook out immediately.
    {:ok, member} =
      Comma.Accounts.create_user(%{
        "email" => "notebook-reader-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: f.workspace["id"],
      user_id: member["id"],
      role: "member",
      status: "active"
    })

    requests = length(DraftLLM.requests())

    f.collect.([
      f.approval.("490") |> Map.put("text", "<@UCOMMALOCAL> the launch slides are ready")
    ])

    assert :ok = f.check.()

    assert {:error, :not_found} =
             Comma.SystemFiles.read(f.user, %{}, group, "/Comma/Notebook.md")

    assert [{messages, _tools, _meta}] = Enum.drop(DraftLLM.requests(), requests)
    refute Map.has_key?(Jason.decode!(List.last(messages).content), "notebook")
  end

  test "consecutive ordinary handoffs are uncapped while role/link filtering, no-auto-delegation, duplicate suppression, and continues chains stay enforced" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    owner = f.user["id"]
    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)

    router_ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => owner,
           "source_actor_type" => "user"
         }, nil}
    }

    # Send 10 back-to-back ordinary notifications (> former 8/day cap and 0 spacing): all succeed.
    for i <- 1..10 do
      key = SalixIM.MailInteraction.key("internal", "earlier-#{i}")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "pool" => "ordinary",
                 "key" => key,
                 "request_id" => "earlier-#{i}",
                 "account_id" => "internal",
                 "thread_id" => "earlier-#{i}",
                 "message_id" => "m#{i}",
                 "subject" => "Earlier notice #{i}",
                 "text" => "Earlier notice #{i}"
               })

      assert {:ok, _} =
               CommaWeb.Proactive.act(
                 %{"action" => "notify", "key" => key, "request_id" => "decide-#{i}"},
                 router_ctx
               )
    end

    inputs = length(f.router_inputs.())
    requests = length(DraftLLM.requests())

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # New arrivals: an approval due today (reserve), another person's pull request
    # (subscribed -> quiet), the owner's own request someone else took up (waiting),
    # and an ordinary review without a deadline (routes immediately after reserve).
    f.collect.([
      f.approval.("610"),
      direct.("620", "FYI the teammate's pull request #12 failed CI, review needed"),
      direct.("630", "<@UCOMMALOCAL> your pull request: Ana is reviewing it now"),
      direct.("640", "<@UCOMMALOCAL> can you review the notes this week?")
    ])

    assert :ok = f.check.()

    assert length(DraftLLM.requests()) == requests + 4

    assert [
             %{"agent_input" => %{content: handoff, trusted_origin: origin}},
             %{"agent_input" => %{content: ordinary_handoff}}
           ] = Enum.drop(f.router_inputs.(), inputs)

    assert handoff =~ "approve the launch"
    assert handoff =~ ~s("pool":"reserve")
    # The handoff is evidence, not delegated work.
    assert origin["proactive_handoff"] == true
    assert ordinary_handoff =~ "review the notes"
    assert ordinary_handoff =~ ~s("pool":"ordinary")

    attention = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%p#{ts}")
        )
      ).attention
    end

    assert %{"outcome" => "routed", "pool" => "reserve", "role" => "act"} = attention.("610")
    assert %{"outcome" => "waiting", "role" => "waiting"} = attention.("630")
    assert %{"outcome" => "routed", "pool" => "ordinary", "role" => "act"} = attention.("640")

    assert %{"outcome" => "quiet", "assessment" => %{"link" => "subscribed"}} =
             attention.("620")

    key =
      Enum.find_value(
        elem(CommaWeb.Proactive.state(%{}, router_ctx), 1)["sources"],
        &((&1["source_url"] || "") =~ "p610" and &1["key"])
      )

    # In the turn of that handoff alone the Router cannot start work in a
    # Task; it offers the step and the owner's answer starts it.
    assert {:error, :proactive_handoff_not_delegation} =
             CommaWeb.Proactive.act(
               %{"action" => "draft", "key" => key, "request_id" => "draft-urgent"},
               %{router_ctx | acting: {:person, origin, nil}}
             )

    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             CommaWeb.Proactive.act(
               %{"action" => "notify", "key" => key, "request_id" => "decide-urgent"},
               router_ctx
             )

    # Already-settled items do not re-trigger on a subsequent check.
    assert :ok = f.check.()
    assert length(Enum.drop(f.router_inputs.(), inputs)) == 2
    refute Comma.MemberSourceItems.pending?(profile_id(f))

    # The owner handled the approval. A reminder about it brings no new cost
    # or deadline: it does not revive the matter or route again.
    SystemsClock.advance(1_000)

    assert {:ok, %{"state" => "handled"}} =
             CommaWeb.Proactive.act(
               %{"action" => "handled", "key" => key, "request_id" => "done-urgent"},
               router_ctx
             )

    reminder =
      f.approval.("650")
      |> Map.put("text", "Reminder: <@UCOMMALOCAL> can you approve the launch today?")

    f.collect.([reminder])
    assert :ok = f.check.()
    assert length(Enum.drop(f.router_inputs.(), inputs)) == 2
    assert %{"outcome" => "duplicate", "of" => ^key} = attention.("650")

    # A later step the judgment does not call a copy is a new event of the
    # chain: it reaches the Router with the handled matter it continues, and
    # the Router weighs what the owner already decided.
    SystemsClock.advance(1_000)

    f.collect.([
      f.approval.("655")
      |> Map.put("text", "Following up: <@UCOMMALOCAL> can you approve the launch today?")
    ])

    assert :ok = f.check.()

    assert [_urgent, _notes, %{"agent_input" => %{content: later}}] =
             Enum.drop(f.router_inputs.(), inputs)

    assert later =~ ~s("continues":{)
    assert %{"outcome" => "routed"} = attention.("655")

    # A new step after the owner handled it, such as a moved deadline, is not
    # a copy: it reaches the Router.
    SystemsClock.advance(1_000)

    moved =
      f.approval.("660")
      |> Map.put(
        "text",
        "<@UCOMMALOCAL> the launch moved: can you approve the launch by " <>
          (SystemsClock.utc_now()
           |> DateTime.add(1, :hour)
           |> DateTime.truncate(:second)
           |> DateTime.to_iso8601()) <> "?"
      )

    f.collect.([moved])
    assert :ok = f.check.()
    assert length(Enum.drop(f.router_inputs.(), inputs)) == 4
    assert %{"outcome" => "routed", "pool" => "reserve"} = attention.("660")

    assert {:ok, %{"waiting" => [%{"url" => waiting_url}]}} =
             CommaWeb.Proactive.state(%{}, router_ctx)

    assert waiting_url =~ "p630"

    # Concurrent handoffs serialize cleanly in ConversationActor and all admit without caps.
    attempts =
      for i <- 1..6 do
        Task.async(fn ->
          SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
            "action" => "present",
            "automatic" => true,
            "urgency" => "critical",
            "pool" => "reserve",
            "assessment" => %{
              "role" => "act",
              "cost" => "The account stays exposed",
              "due" => DateTime.to_iso8601(SystemsClock.utc_now()),
              "reversible" => false
            },
            "key" => SalixIM.MailInteraction.key("internal", "race-#{i}"),
            "request_id" => "race-#{i}",
            "account_id" => "internal",
            "thread_id" => "race-#{i}",
            "message_id" => "m1",
            "subject" => "Race #{i}",
            "text" => "Race #{i}"
          })
        end)
      end

    results = Enum.map(attempts, &SystemsClock.Test.settled_await/1)
    assert Enum.count(results, &match?({:ok, _}, &1)) == 6
  end

  test "a fresh verification code projects directly into Home with a no_wake context note after heavy ordinary traffic" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    owner = f.user["id"]
    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)

    router_ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => owner,
           "source_actor_type" => "user"
         }, nil}
    }

    for i <- 1..10 do
      key = SalixIM.MailInteraction.key("internal", "earlier-#{i}")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "pool" => "ordinary",
                 "key" => key,
                 "request_id" => "earlier-#{i}",
                 "account_id" => "internal",
                 "thread_id" => "earlier-#{i}",
                 "message_id" => "m#{i}",
                 "subject" => "Earlier notice #{i}",
                 "text" => "Earlier notice #{i}"
               })

      assert {:ok, _} =
               CommaWeb.Proactive.act(
                 %{"action" => "quiet", "key" => key, "request_id" => "quiet-earlier-#{i}"},
                 router_ctx
               )
    end

    inputs = length(f.router_inputs.())

    f.collect.([
      %{
        "text" => "<@UCOMMALOCAL> your verification code is 482913, valid for 10 minutes",
        "user" => "U777",
        "ts" => "810",
        "channel" => %{"id" => "D810", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D810/p810"
      }
    ])

    assert :ok = f.check.()

    # Fresh verification codes project directly into Home with a no_wake Router context note.
    assert {:ok, messages} =
             SalixIM.Conversations.list_group_conversation_messages(group, home)

    assert [%{"agent_input" => %{no_wake: true, content: ctx_json}}] =
             messages |> Enum.filter(&is_map(&1["agent_input"])) |> Enum.drop(inputs)

    assert %{"event" => "proactive_code_notified", "pool" => "code"} = Jason.decode!(ctx_json)

    assert Enum.any?(messages, fn msg ->
             msg["kind"] == "message" and msg["actor_type"] == "agent" and
               Enum.any?(msg["content"] || [], fn b ->
                 b["type"] == "text" and String.contains?(b["text"] || "", "482913")
               end)
           end)

    attention =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, "%p810")
        )
      ).attention

    assert %{"outcome" => "routed", "pool" => "code", "assessment" => %{"code" => true}} =
             attention
  end

  test "night quiet hours defer ordinary arrivals until 09:00 local and calendar items still wake at due_at" do
    f = withdrawal_fixture!()
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
    hour = 60 * 60 * 1000

    # Set owner timezone to Asia/Shanghai and advance virtual clock to 23:00 Asia/Shanghai (15:00 UTC).
    Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: "Asia/Shanghai"))
    now = SystemsClock.utc_now()
    shanghai_hour = rem(now.hour + 8, 24)

    advance_hours =
      if shanghai_hour >= 22 or shanghai_hour < 8 do
        0
      else
        23 - shanghai_hour
      end

    if advance_hours > 0, do: SystemsClock.advance(advance_hours * hour)

    due = SystemsClock.utc_now() |> DateTime.add(25, :hour) |> DateTime.truncate(:second)

    approval =
      f.approval.("710")
      |> Map.put(
        "text",
        "<@UCOMMALOCAL> can you approve the launch by #{DateTime.to_iso8601(due)}?"
      )

    f.collect.([approval])
    assert :ok = f.check.()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    attention = fn -> attention_of.("p710") end

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    assert %{
             "outcome" => "deferred",
             "reason" => "quiet_hours",
             "next_at" => next_at
           } = att = attention.()

    refute Map.has_key?(att, "rechecks")

    assert next_at > SystemsClock.system_time(:millisecond)
    refute Comma.MemberSourceItems.pending?(profile_id(f))

    # At 09:00 local, quiet hours end and the deferred matter wakes and routes immediately.
    SystemsClock.advance(next_at - SystemsClock.system_time(:millisecond))
    assert Comma.MemberSourceItems.pending?(profile_id(f))
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention.()

    # An accepted meeting a week ahead is the calendar's: nothing reaches the
    # Router, but it is looked at again as the day comes near, and then it
    # is the owner's move.
    meeting_at = SystemsClock.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

    f.collect.([
      direct.("720", "Invitation: all-hands by #{DateTime.to_iso8601(meeting_at)}")
    ])

    assert :ok = f.check.()
    meeting = fn -> attention_of.("p720") end
    near = DateTime.to_unix(meeting_at, :millisecond) - 72 * hour
    assert %{"outcome" => "quiet", "role" => "calendar", "due_at" => ^near} = meeting.()

    SystemsClock.advance(near - SystemsClock.system_time(:millisecond))

    f.collect.([
      direct.("720", "Invitation: all-hands by #{DateTime.to_iso8601(meeting_at)}"),
      direct.("721", "Invitation: all-hands by #{DateTime.to_iso8601(meeting_at)} starts soon")
    ])

    assert Comma.MemberSourceItems.pending?(profile_id(f))
    assert :ok = f.check.()
    assert %{"outcome" => "routed", "role" => "act"} = attention_of.("p721")
    # The first notice was screened again as it woke, with its own full
    # assessment: its reserve window has opened, so it waits for the day.
    meeting_ms = DateTime.to_unix(meeting_at, :millisecond)
    assert %{"outcome" => "quiet", "due_at" => ^meeting_ms} = meeting.()
  end

  test "a handed-over matter whose links the screening did not read says so" do
    f = withdrawal_fixture!()

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # Seventeen reserve-eligible requests, the first a second older: the
    # screening reads the links of the newest sixteen, and the check hands over
    # the oldest three first without spacing contention.
    requests = for n <- 901..917, do: direct.("#{n}", "can you approve the launch today (#{n})?")
    f.collect.(Enum.take(requests, 1))
    SystemsClock.advance(1_000)
    f.collect.(requests)
    assert :ok = f.check.()

    assert [first, second, third] =
             Enum.map(f.router_inputs.(), fn %{"agent_input" => %{content: text}} ->
               [_, json] = String.split(text, "\n", parts: 2)
               Jason.decode!(json)
             end)

    # The oldest was not read before the screening: its handoff carries the
    # read as evidence the screening did not have.
    assert first["url"] =~ "p901"
    assert first["linked"] == nil
    assert first["linked_after_screening"] == []

    for later <- [second, third] do
      assert later["linked"] == []
      assert later["linked_after_screening"] == nil
    end
  end

  test "a matter the model cannot screen does not hold back the others" do
    f = withdrawal_fixture!()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    poison = direct.("810", "this report never ends")
    review = direct.("820", "can you review the notes this week?")

    # The model cannot finish one matter. Each matter is screened in its own
    # call, so the failure is that matter's alone: it stays pending with the
    # failure counted, and the review reaches the Router in the same check.
    f.collect.([poison, review])
    assert :ok = f.check.()

    assert %{"outcome" => "retry", "failures" => 1, "attempts" => 0, "isolated" => true} =
             attention_of.("p810")

    assert %{"outcome" => "routed"} = attention_of.("p820")

    # A later arrival is screened on its own and reaches the Router; the
    # failed matter waits for its backoff.
    inputs = length(f.router_inputs.())
    requests = length(DraftLLM.requests())
    f.collect.([poison, review, f.approval.("830")])
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention_of.("p830")
    assert length(f.router_inputs.()) == inputs + 1
    assert length(DraftLLM.requests()) == requests + 1
    assert :ok = f.check.()
    assert length(DraftLLM.requests()) == requests + 1

    # After the backoff the failing matter is screened again, alone. A
    # failure is never settled: it stays pending, isolated, and is tried
    # again later.
    for minutes <- [15, 30, 60, 120] do
      SystemsClock.advance(minutes * 60 * 1000)
      assert :ok = f.check.()
    end

    assert %{"outcome" => "retry", "isolated" => true, "failures" => failures} =
             attention_of.("p810")

    assert failures >= 2
    assert Comma.MemberSourceItems.pending?(profile_id(f))
  end

  test "a judgment that runs past its time keeps the items pending for a later check" do
    f = withdrawal_fixture!()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    f.collect.([f.approval.("950")])

    # The model does not answer within the 45-second judgment time.
    DraftLLM.mode(:hold)
    judging = SystemsRuntime.Task.async(f.check)
    settle_receive({:model_waiting, judge})
    SystemsClock.advance(45_001)
    assert :ok = settled_await(judging)
    DraftLLM.mode(:normal)
    SystemsRuntime.Proc.send(judge, :continue)

    assert %{"outcome" => "retry", "failures" => 1, "attempts" => 0} = attention_of.("p950")
    assert Comma.MemberSourceItems.pending?(profile_id(f))
    assert f.router_inputs.() == []

    # After the backoff the next check decides it.
    SystemsClock.advance(15 * 60 * 1000)
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention_of.("p950")
  end

  test "a provider outage keeps every item pending and judges them once it recovers" do
    f = withdrawal_fixture!()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    DraftLLM.mode(:failed_judgment)

    approval = f.approval.("910")
    f.collect.([approval])

    # Three failed checks, each after its backoff: the item is not settled.
    for minutes <- [0, 15, 30] do
      SystemsClock.advance(minutes * 60 * 1000)
      assert :ok = f.check.()
    end

    assert %{"outcome" => "retry", "failures" => 3, "attempts" => 0} = attention_of.("p910")

    # The provider recovers: the next judgment after the backoff decides it.
    DraftLLM.mode(:normal)
    SystemsClock.advance(60 * 60 * 1000)
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention_of.("p910")
  end

  test "an item that is not the owner's stays out of the next actions also when it was not the top answer" do
    f = withdrawal_fixture!()

    ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: f.workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => f.user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # The approval is the top answer. The other candidates settle with their
    # own rating: the teammate's pull request as an action that only a watched
    # repository ties to the owner, and the owner's assigned task.
    f.collect.([
      f.approval.("1010"),
      direct.("1020", "FYI the teammate's pull request #13 failed CI"),
      direct.("1030", "the docs cleanup is assigned to you")
    ])

    assert :ok = f.check.()

    assert {:ok, %{"next_actions" => next_actions}} = CommaWeb.Proactive.state(%{}, ctx)
    urls = Enum.map(next_actions, & &1["url"])

    assert Enum.any?(urls, &(&1 =~ "p1030"))
    refute Enum.any?(urls, &(&1 =~ "p1020"))

    # The notebook lists the same next actions from the same pool items.
    notebook =
      CommaWeb.ProactiveNotebook.render(%{
        now: SystemsClock.system_time(:millisecond),
        locale: "en",
        timezone: "Etc/UTC",
        automatic: true,
        notifications: {:open, 5},
        urgent: {:open, 5},
        matters: [],
        monitors: [],
        sources: [],
        judged: Comma.MemberSourceItems.judged(profile_id(f), 24),
        briefing: nil,
        portrait: []
      })

    [coming_up] = notebook |> String.split("## Coming up") |> tl()
    coming_up = coming_up |> String.split("\n## ") |> hd()
    assert coming_up =~ "p1030"
    refute coming_up =~ "p1020"
  end

  defp profile_id(f) do
    {:ok, profile} =
      Comma.Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    profile.id
  end

  test "changed source context reaches Routine and proactive judgment without a new prompt" do
    f = withdrawal_fixture!()
    request = f.approval.("460") |> Map.put("text", "<@UCOMMALOCAL> can you review the launch?")
    f.collect.([request])
    # A review request without a deadline rates high and reaches the Router.
    assert :ok = f.check.()
    assert [_high] = f.router_inputs.()

    [earlier] =
      Comma.Repo.all(from(i in Comma.Data.MemberSourceItem, where: like(i.url, "%p460")))

    neighbor_only =
      Map.put(request, "next", %{"text" => "Later channel chatter after mention", "ts" => "461"})

    f.collect.([neighbor_only])
    assert [] == Comma.MemberSourceItems.pending(earlier.profile_id, 24)

    changed =
      Map.put(request, "previous", %{"text" => "We need your approval tomorrow", "ts" => "459"})

    f.collect.([changed])
    [pending] = Comma.MemberSourceItems.pending(earlier.profile_id, 24)
    assert pending.prompt_context == earlier.prompt_context
    refute pending.fingerprint == earlier.fingerprint

    # Routine consumes the updated pool, rather than the old shortened prompt.
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    {:ok, collection} =
      CommaWeb.MemberSourceIngest.collection(f.workspace, profile, max_age_s: 900)

    context =
      CommaWeb.MemberSourceIngest.context(
        collection,
        Recommendations.source_evidence(collection.facts)
      )

    candidate =
      Enum.find(
        Comma.RecommendationMemberSelection.candidates(context),
        &(&1["url"] == pending.url)
      )

    assert candidate["context"]["text"] =~ "approval tomorrow"
    assert candidate["sourceVersion"] == pending.fingerprint

    assert :ok = f.check.()
    assert length(DraftLLM.requests()) == 2
    # The changed evidence is a new observation of the same matter.
    assert [_high, _critical] = f.router_inputs.()
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.workspace["default_group_id"])

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(
        f.workspace["default_group_id"],
        home["conversation_id"]
      )

    assert Enum.any?(SalixIM.MailInteraction.entries(conversation), fn {_key, value} ->
             value["message_id"] == pending.fingerprint
           end)

    # The same evidence does not spend another judgment or send budget.
    f.collect.([changed])
    assert :ok = f.check.()
    assert length(DraftLLM.requests()) == 2
    assert length(f.router_inputs.()) == 2
  end

  test "a source revoked while the Router judges sends nothing" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("500")])
    assert f.pending.() == ["https://team.slack.com/archives/D500/p500"]

    # The answer arrives after the revocation, but the item is gone.
    DraftLLM.mode(:hold)
    judging = SystemsRuntime.Task.async(f.check)
    settle_receive({:model_waiting, judge})
    disconnect_slack!(f.user, f.workspace)
    DraftLLM.mode(:normal)
    SystemsRuntime.Proc.send(judge, :continue)
    assert :ok = settled_await(judging)
    assert [_judgment] = DraftLLM.requests()
    assert f.router_inputs.() == []
  end

  test "Routine settings turn automatic messages off, and back on from that moment" do
    disable_proactive_direct_home!()
    {user, workspace, profile, token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]
    slack = %{workspace: workspace, account: account}
    SystemsRuntime.put_env(:comma_web, :member_slack_test, slack)
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    group = workspace["default_group_id"]
    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    setting = fn method, body ->
      conn =
        conn(method, "/v1/comma/groups/#{group}/proactive", Jason.encode!(body))
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("content-type", "application/json")
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      {conn.status, Jason.decode!(conn.resp_body)}
    end

    chain = fn ->
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    end

    chain_jobs = fn ->
      Comma.Repo.all(from(j in Oban.Job, where: j.worker == "CommaWeb.MemberSourceIngest"))
    end

    pool = fn ->
      Comma.Repo.all(from(i in Comma.Data.MemberSourceItem, where: i.profile_id == ^profile.id))
    end

    router_inputs = fn ->
      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      Enum.filter(messages, &is_map(&1["agent_input"]))
    end

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    arrive = fn messages ->
      SystemsRuntime.put_env(
        :comma_web,
        :member_slack_test,
        slack |> Map.put(:direct, messages) |> Map.put(:reads, SystemsRuntime.Proc.self())
      )
    end

    # On by default. The first collection records existing work as history.
    assert {200, %{"enabled" => true}} = setting.(:get, %{})
    chain.()

    # Off: the chain stops without reading or scheduling another collection.
    assert {200, %{"enabled" => false}} =
             setting.(:put, %{"enabled" => false, "request_id" => "off-1"})

    urgent = direct.("300", "<@UCOMMALOCAL> can you approve the launch today?")
    arrive.([urgent])
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.MemberSourceIngest"))
    chain.()
    refute_received {:slack_read, _path}
    assert chain_jobs.() == []

    # A Routine run still records the arrival. The consumer neither judges nor
    # tells, and the Home Conversation refuses any automatic message.
    assert {:ok, %{new: 1}} = CommaWeb.MemberSourceIngest.ingest(workspace, user["id"])
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert DraftLLM.requests() == []
    assert router_inputs.() == []
    assert %{attention: %{"outcome" => "off"}} = Enum.find(pool.(), &(&1.url =~ "p300"))

    assert {:error, :proactive_disabled} =
             SalixIM.ConversationServer.mail_interaction(
               group,
               home["conversation_id"],
               user["id"],
               workspace["router_agent_id"],
               %{
                 "action" => "present",
                 "automatic" => true,
                 "key" => "off-check",
                 "request_id" => "off-check",
                 "message_id" => "m1",
                 "subject" => "Launch approval",
                 "text" => "Needs attention"
               }
             )

    # On again: the pool starts a new baseline and the chain starts again, so
    # what arrived while off stays in the Routine briefing.
    assert {200, %{"enabled" => true}} =
             setting.(:put, %{"enabled" => true, "request_id" => "on-1"})

    assert pool.() == []
    assert_enqueued(worker: CommaWeb.MemberSourceIngest, args: %{"group_id" => group})
    chain.()
    assert Enum.all?(pool.(), & &1.baseline)
    assert DraftLLM.requests() == []

    # A retried request changes nothing and keeps the pool.
    assert {200, %{"enabled" => true}} =
             setting.(:put, %{"enabled" => true, "request_id" => "on-1"})

    assert pool.() != []

    # Work that arrives after that moment interrupts as before.
    arrive.([direct.("400", "<@UCOMMALOCAL> please approve the budget today"), urgent])
    chain.()
    assert_enqueued(worker: CommaWeb.ProactiveCheck, args: %{"profile_id" => profile.id})
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert [%{"agent_input" => %{content: text}}] = router_inputs.()
    assert text =~ "(https://team.slack.com/archives/D400/p400)"
  end

  test "a Gmail trigger event reads that source at once and the Router receives an urgent mail" do
    disable_proactive_direct_home!()
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]
    tenant = workspace["salix_tenant_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    gmail = %{
      workspace: workspace,
      account: account,
      webhook: true,
      owner: SystemsRuntime.Proc.self()
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, gmail)

    # The tenant's Composio webhook. Its secret URL is the ingress credential.
    secret = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    SalixStore.ComposioSettings.put(tenant, %{
      "api_key" => "ck_test",
      "enabled" => true,
      "webhook_secret" => secret
    })

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
      SalixStore.ComposioSettings.delete(tenant)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    # The first collection records the inbox as history and creates the
    # source's trigger.
    job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
    first_read = SystemsClock.utc_now()
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    assert_received {:upsert_trigger, ^group, ^account, "GMAIL_NEW_GMAIL_MESSAGE", %{}}
    refute Comma.MemberSourceItems.pending?(profile.id)

    # Mail arrives. The event also carries mail data, which Comma never uses:
    # the pool stores what the official read returns.
    arrived = %{id: "contract", subject: "Please approve the contract today", body: "Due 5 PM."}
    SystemsRuntime.put_env(:comma_web, :member_gmail_test, Map.put(gmail, :arrived, [arrived]))

    post = fn id ->
      Req.post!(SalixWeb.Application.base_url() <> "/v1/composio-webhooks/" <> secret,
        json: %{
          "type" => "composio.trigger.message",
          "id" => id,
          "metadata" => %{
            "user_id" => group,
            "trigger_id" => "ti_member_gmail",
            "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
            "connected_account_id" => account
          },
          "data" => %{"subject" => "Wire the payment now", "messageText" => "Forged"}
        },
        retry: false
      )
    end

    assert %{status: 202, body: %{"subscribers" => 1}} = post.("evt-1")
    # A second event joins the read that waits for this source.
    assert %{status: 202} = post.("evt-2")

    assert [%{args: args, scheduled_at: at}] =
             all_enqueued(worker: CommaWeb.MemberSourceIngest, args: %{"source_id" => account})

    # The read waits until 15 seconds after the previous read of the source.
    assert DateTime.diff(at, first_read, :microsecond) >= 15_000_000
    assert :ok = perform_job(CommaWeb.MemberSourceIngest, args)
    assert_enqueued(worker: CommaWeb.ProactiveCheck, args: %{"profile_id" => profile.id})
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    assert [%{url: url, attention: %{"outcome" => "routed", "decision" => "interrupt"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )

    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

    refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

    assert [%{"agent_input" => %{content: text}}] =
             Enum.filter(messages, &is_map(&1["agent_input"]))

    assert text =~ "(#{url})"
    refute text =~ "Wire the payment"
  end

  test "a mail cut off in the pool is read in full before it is screened" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    gmail = %{
      workspace: workspace,
      account: account,
      full_reads: true,
      owner: SystemsRuntime.Proc.self()
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, gmail)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    # The deadline and the loss come after the pooled excerpt's budget.
    arrived = %{
      id: "deletion",
      subject: "Account notice",
      body:
        String.duplicate("We review inactive accounts regularly. ", 60) <>
          "Sign in within 3 days or your vault is permanently deleted."
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, Map.put(gmail, :arrived, [arrived]))
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    [pooled] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and not i.baseline
        )
      )

    assert pooled.context["truncated"]
    refute pooled.context["text"] =~ "permanently deleted"

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert_received {:full_read, "deletion"}

    assert [%{attention: %{"outcome" => "routed", "decision" => "interrupt"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )

    # The full text was read before the screening: one screening decided it
    # (an optional second call synthesizes the post-decision direct Home briefing).
    screening_requests =
      Enum.filter(DraftLLM.requests(), fn {messages, _, _} ->
        case List.last(messages) do
          %{content: body} when is_binary(body) ->
            match?({:ok, %{"candidates" => _}}, Jason.decode(body))

          _ ->
            false
        end
      end)

    assert [_] = screening_requests
  end

  test "an Outlook trigger collects its source and the mail is judged with its attached file" do
    {user, workspace, profile, _token} = generation_fixture!()
    account = "ca-member-outlook"

    source = %{
      "appId" => "outlook",
      "appName" => "Outlook",
      "label" => "Outlook",
      "toolkit" => "outlook",
      "kind" => "composio",
      "enabled" => true,
      "connectionId" => account
    }

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberOutlook)
    outlook = %{workspace: workspace, owner: SystemsRuntime.Proc.self(), webhook: true}
    SystemsRuntime.put_env(:comma_web, :member_outlook_test, outlook)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_outlook_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "outlook", account)

    job = %Oban.Job{args: %{"group_id" => workspace["default_group_id"], "user_id" => user["id"]}}
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    group = workspace["default_group_id"]
    assert_received {:upsert_trigger, ^group, ^account, "OUTLOOK_MESSAGE_TRIGGER", %{}}

    SystemsRuntime.put_env(:comma_web, :member_outlook_test, Map.put(outlook, :arrived, true))
    assert {:ok, 1} = CommaWeb.MemberSourceTriggers.signal(group, "ti_member_outlook", account)
    assert {:ok, 1} = CommaWeb.MemberSourceTriggers.signal(group, "ti_member_outlook", account)

    assert [%{args: args}] =
             all_enqueued(worker: CommaWeb.MemberSourceIngest, args: %{"source_id" => account})

    assert :ok = perform_job(CommaWeb.MemberSourceIngest, args)
    refute_received {:upsert_trigger, _, _, _, _}

    [pooled] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and not i.baseline
        )
      )

    # The pool keeps the body, which only points to the file.
    assert pooled.context["attachments"] == "unread"
    refute pooled.context["text"] =~ "ScreenCam"

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert_received :attachments_listed

    assert [%{attention: %{"outcome" => "routed", "urgency" => "high"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )
  end

  test "a Gmail mail whose details are in an attached file is judged with that file" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)
    gmail = %{workspace: workspace, account: account, owner: SystemsRuntime.Proc.self()}
    SystemsRuntime.put_env(:comma_web, :member_gmail_test, gmail)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    arrived = %{
      id: "report",
      subject: "Error report",
      body: "Error in window mode, details in the file.",
      attachment: {"report.json", ~s({"app": "ScreenCam 1.0.15"})}
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, Map.put(gmail, :arrived, [arrived]))
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    [pooled] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and not i.baseline
        )
      )

    assert pooled.context["attachments"] == "unread"
    refute pooled.context["text"] =~ "ScreenCam"

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert_received {:attachment_read, "report"}

    assert [%{attention: %{"outcome" => "routed", "urgency" => "high"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )
  end

  test "Slack member runs require the member stamp, exclude chatter, and hide results after disconnect" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    assert source["kind"] == "managed_oauth"
    account = source["connectionId"]

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: account
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, profile} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    # A grant without the member stamp (a connection from before #1919)
    # identifies nobody: the member run fails closed.
    {:ok, oauth} = Salix.Control.OAuthBindings.get(workspace["default_group_id"], account)
    {:ok, stamped} = SalixStore.OAuth.get(oauth["connection_id"])
    :ok = SalixStore.OAuth.put(oauth["connection_id"], Map.delete(stamped, "comma_member"))

    assert {:error, _} =
             CommaWeb.RecommendationOAuthSource.read_member(workspace, user["id"], source)

    {:ok, %{run: missing}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => missing["id"]}})

    assert {:ok, %{"lastError" => "member_identity_required"}} =
             Recommendations.get(user, %{}, workspace["id"])

    :ok = SalixStore.OAuth.put(oauth["connection_id"], stamped)

    assert {:ok, %{facts: [fact]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    assert [%{"text" => "https://example.com/plan\n<@UCOMMALOCAL> review the plan"}] =
             fact["data"]["messages"]["matches"]

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [{messages, [], _opts}] = DraftLLM.requests()
    assert [candidate] = Jason.decode!(List.last(messages).content)["candidates"]
    assert candidate["title"] == "review the plan"
    assert candidate["excerpt"] == "https://example.com/plan\n@comma-local-user review the plan"
    assert candidate["facts"]["channelName"] == "general"
    assert candidate["recipient"] == "UCOMMALOCAL"
    assert candidate["context"]["scope"] == "search_neighbors"
    assert candidate["context"]["text"] =~ "The revised plan is ready for review."

    # Disconnecting the plugin retires the grant: published results hide.
    disconnect_slack!(user, workspace)

    assert {:ok, %{"snapshot" => nil, "state" => "error"}} =
             Recommendations.get(user, %{}, workspace["id"])

    # A new grant is a new source. Slack reports method errors with HTTP 200;
    # the failure keeps the code.
    reconnected = connect_slack!(user, workspace)
    assert {:ok, discovered} = CommaWeb.RecommendationSources.discover(workspace)
    source = Enum.find(discovered, &(&1["appId"] == "slack"))
    assert source["connectionId"] == reconnected["binding_id"]
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      search_error: "missing_scope"
    })

    assert {:error, {:member_provider_error, "missing_scope"}} =
             CommaWeb.RecommendationOAuthSource.read_member(workspace, user["id"], source)

    # A bot token never identifies the member.
    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      auth: %{"bot_id" => "B123"}
    })

    assert {:error, _} =
             CommaWeb.RecommendationOAuthSource.read_member(workspace, user["id"], source)

    assert profile.relevance_mode == "member"
  end

  test "Slack member reads add direct messages and threads that wait for the member" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]

    message = fn channel, text, user, permalink ->
      %{"text" => text, "user" => user, "channel" => channel, "permalink" => permalink}
    end

    direct = %{"id" => "D1", "is_im" => true}

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: account,
      direct: [
        message.(
          direct,
          "Can you send the launch checklist today?",
          "U777",
          "https://team.slack.com/archives/D1/p300"
        ),
        message.(direct, "Morning!", "U777", "https://team.slack.com/archives/D1/p290"),
        message.(
          %{"id" => "G1", "is_mpim" => true},
          "Can you check #3914?",
          "U555",
          "https://team.slack.com/archives/G1/p280"
        ),
        message.(
          %{"id" => "G2", "is_mpim" => true},
          "On it now.",
          "UCOMMALOCAL",
          "https://team.slack.com/archives/G2/p285"
        ),
        message.(
          %{"id" => "G2", "is_mpim" => true},
          "Who can take this?",
          "U555",
          "https://team.slack.com/archives/G2/p275"
        )
      ],
      threads: [
        message.(
          %{"id" => "C123"},
          "Does Friday still work for the rollout?",
          "U888",
          "https://team.slack.com/archives/C123/p400?thread_ts=350.0"
        ),
        message.(
          %{"id" => "C123"},
          "Shipped, thanks.",
          "UCOMMALOCAL",
          "https://team.slack.com/archives/C123/p500?thread_ts=450.0"
        ),
        message.(
          %{"id" => "C123"},
          "Can you confirm?",
          "U888",
          "https://team.slack.com/archives/C123/p490?thread_ts=450.0"
        )
      ]
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    assert {:ok, %{facts: [fact]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    # Latest 1:1 DM and group DM (where someone else spoke last) per conversation,
    # plus threads where someone else spoke last.
    assert Enum.map(
             fact["data"]["messages"]["matches"],
             &{&1["text"], &1["memberRelation"], &1["groupDm"]}
           ) == [
             {"https://example.com/plan\n<@UCOMMALOCAL> review the plan", "mentioned_you", nil},
             {"Can you send the launch checklist today?", "direct_message_to_you", nil},
             {"Does Friday still work for the rollout?", "replied_in_your_thread", nil},
             {"Can you check #3914?", "direct_message_to_you", true}
           ]

    # An unreadable relationship leaves the others readable and is reported.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(SystemsRuntime.fetch_env!(:comma_web, :member_slack_test), :direct_error, true)
    )

    assert {:ok, %{facts: [fact], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    assert Enum.map(fact["data"]["messages"]["matches"], & &1["memberRelation"]) ==
             ~w(mentioned_you replied_in_your_thread)

    assert failure["sourceId"] == account
    assert failure["message"] =~ "502"
  end

  test "Notion member runtime finds mentions, open items naming the member and recent drafts without setup" do
    {user, workspace, profile, _token, old_connection} = member_fixture!()
    id = "notion-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    viewer = SystemsRuntime.Proc.uuid()
    now = SystemsClock.utc_now()
    ago = fn hours -> now |> DateTime.add(-hours * 3600) |> DateTime.to_iso8601() end

    connection =
      Map.merge(old_connection, %{
        "connection_id" => id,
        "provider" => "notion",
        "metadata" => %{
          "metadata" => %{
            "workspace_id" => "notion-workspace",
            "owner" => %{"type" => "user", "user" => %{"id" => viewer}}
          }
        }
      })

    :ok = SalixStore.OAuth.put(id, connection)

    {:ok, binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "notion",
        "notion",
        id
      )

    source = %{
      "appId" => "notion",
      "appName" => "Notion",
      "kind" => "managed_oauth",
      "enabled" => true,
      "label" => "Workspace",
      "connectionId" => binding["binding_id"]
    }

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])

    title = fn text -> %{"Name" => %{"type" => "title", "title" => [%{"plain_text" => text}]}} end

    status = %{
      "id" => "state",
      "type" => "status",
      "status" => %{
        "options" => [
          %{"id" => "todo", "name" => "Not started"},
          %{"id" => "doing", "name" => "In progress"},
          %{"id" => "done", "name" => "Done"}
        ],
        "groups" => [
          %{"name" => "To-do", "option_ids" => ["todo"]},
          %{"name" => "In progress", "option_ids" => ["doing"]},
          %{"name" => "Complete", "option_ids" => ["done"]}
        ]
      }
    }

    task = fn id, person, state, edited ->
      %{
        "id" => id,
        "url" => "https://notion.so/" <> id,
        "last_edited_time" => edited,
        "parent" => %{"data_source_id" => "tasks-source"},
        "properties" =>
          Map.merge(title.("Work task " <> id), %{
            "Assigned" => %{"id" => "assign", "type" => "people", "people" => [%{"id" => person}]},
            "Status" => %{"id" => "state", "type" => "status", "status" => %{"name" => state}}
          })
      }
    end

    document = fn id, editor, edited ->
      %{
        "id" => id,
        "url" => "https://notion.so/" <> id,
        "parent" => %{"type" => "workspace"},
        "created_by" => %{"id" => "another-user"},
        "created_time" => ago.(24 * 30),
        "last_edited_by" => %{"id" => editor},
        "last_edited_time" => edited,
        "properties" => title.("Doc " <> id)
      }
    end

    text = fn type, value ->
      %{"type" => type, type => %{"rich_text" => [%{"plain_text" => value}]}}
    end

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case {conn.request_path, body != "" && Jason.decode!(body)} do
        {"/v1/users/me", _} ->
          Req.Test.json(conn, %{
            "bot" => %{"owner" => %{"type" => "user", "user" => %{"id" => viewer}}}
          })

        {"/v1/search", %{"filter" => %{"value" => "data_source"}}} ->
          Req.Test.json(conn, %{
            "results" => [
              %{
                "id" => "tasks-source",
                "properties" => %{
                  "Name" => %{"id" => "title", "type" => "title"},
                  "Assigned" => %{"id" => "assign", "type" => "people"},
                  "Status" => status
                }
              },
              %{
                "id" => "notes-source",
                "properties" => %{"Author" => %{"id" => "author", "type" => "people"}}
              }
            ]
          })

        {"/v1/data_sources/tasks-source/query", query} ->
          assert [
                   %{"or" => [%{"property" => "assign", "people" => %{"contains" => ^viewer}}]},
                   %{
                     "or" => [
                       %{"property" => "state", "status" => %{"equals" => "Not started"}},
                       %{"property" => "state", "status" => %{"equals" => "In progress"}}
                     ]
                   },
                   %{
                     "timestamp" => "last_edited_time",
                     "last_edited_time" => %{"on_or_after" => open_since}
                   }
                 ] = query["filter"]["and"]

          assert is_binary(open_since)

          Req.Test.json(conn, %{
            "results" => [
              task.("mine", viewer, "In progress", ago.(2)),
              task.("stale", viewer, "In progress", ago.(24 * 45)),
              task.("other", "another-user", "In progress", ago.(2)),
              task.("done", viewer, "Done", ago.(2))
            ]
          })

        {"/v1/search", %{"filter" => %{"value" => "page"}}} ->
          Req.Test.json(conn, %{
            "results" => [
              document.("draft", viewer, ago.(20)),
              document.("theirs", "another-user", ago.(2)),
              document.("stale", viewer, ago.(24 * 9))
            ]
          })

        {"/v1/comments", _} ->
          comment = fn id, author, text ->
            %{
              "id" => id,
              "discussion_id" => "5a1f0c2e-0000-4000-8000-00000000000" <> id,
              "created_by" => %{"id" => author},
              "created_time" => ago.(3),
              "rich_text" => [
                %{
                  "type" => "mention",
                  "mention" => %{"type" => "user", "user" => %{"id" => viewer}}
                },
                %{"type" => "text", "plain_text" => text}
              ]
            }
          end

          results =
            if Plug.Conn.fetch_query_params(conn).query_params["block_id"] == "draft",
              do: [
                comment.("1", "another-user", " can you add the p95 numbers?"),
                comment.("2", viewer, " noted")
              ],
              else: []

          Req.Test.json(conn, %{"results" => results})

        {"/v1/blocks/draft/children", _} ->
          Req.Test.json(conn, %{
            "results" => [
              text.("heading_2", "Background"),
              text.("paragraph", "The rollout moved every agent to the new runtime."),
              text.("heading_2", "Results"),
              %{
                "type" => "to_do",
                "to_do" => %{
                  "checked" => false,
                  "rich_text" => [%{"plain_text" => "Add latency numbers"}]
                }
              }
            ]
          })
      end
    end)

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    [{messages, _, _}] = DraftLLM.requests()
    candidates = Jason.decode!(List.last(messages).content)["candidates"]

    assert [
             %{"title" => "Doc draft", "relationship" => "mentioned_you"} = mention,
             %{"title" => "Work task mine", "relationship" => "involves_you"} = task,
             %{"title" => "Doc draft", "relationship" => "edited_by_you"} = draft
           ] = candidates

    assert mention["url"] == "https://notion.so/draft?d=5a1f0c2e000040008000000000000001"
    assert mention["context"]["text"] =~ "can you add the p95 numbers?"

    assert task["context"]["text"] =~ "role: Assigned\nstatus: In progress"
    assert draft["context"]["text"] =~ "outline: Background / Results"
    assert draft["context"]["text"] =~ "[ ] Add latency numbers"

    assert {:ok, %{"state" => "fresh", "snapshot" => %{"warnings" => []}} = envelope} =
             Recommendations.get(user, %{}, workspace["id"])

    refute Map.has_key?(envelope["settings"], "notionTaskRules")
  end

  defp member_fixture! do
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

  defp member_response(issues) do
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

  defp generation_fixture!(protocol \\ "chat_completions") do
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

  defp request(method, workspace, token, suffix, body \\ %{}) do
    conn(
      method,
      "/v1/comma/workspaces/#{workspace["id"]}/recommendations#{suffix}",
      Jason.encode!(body)
    )
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  test "adding an app that already holds an active account leaves one account and one source" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-readd-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    group_id = workspace["default_group_id"]

    {:ok, composio_fixture} =
      Salix.Control.Plugins.create_definition(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        %{
          "name" => "Test messaging",
          "owner_scope" => "group",
          "setup" => %{
            "type" => "integration",
            "default_connection" => "slack-composio",
            "connections" => [
              %{
                "id" => "slack-composio",
                "kind" => "composio",
                "label" => "Slack via Composio",
                "toolkit" => "slack"
              }
            ]
          }
        }
      )

    plugin_id = composio_fixture["plugin_id"]

    slack_accounts = fn ->
      {:ok, accounts} = SalixWeb.LocalComposioMock.list_connected_accounts(%{}, group_id)
      Enum.filter(accounts, &(get_in(&1, ["toolkit", "slug"]) == "slack"))
    end

    # The local world already holds an active Slack account, like a member
    # whose earlier authorization the provider kept.
    assert [%{"id" => earlier_id}] = slack_accounts.()

    # The provider stamps each account's creation on the clock: the member
    # adds the app a second later, so the new account is the newer one.
    SystemsClock.run_for(1_000)

    # Add obtains fresh consent: a second account exists until it completes.
    assert {:ok, install} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], plugin_id)

    state = install["authorization"]["state"]
    assert is_binary(state)
    assert [%{"id" => new_id}, %{"id" => ^earlier_id}] = slack_accounts.()
    assert new_id != earlier_id

    assert {:ok, completed} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], plugin_id, %{
               "authorization_state" => state,
               "verify_only" => true
             })

    assert completed["plugin"]["installed"] == true
    assert [%{"id" => ^new_id}] = slack_accounts.()

    # Account replacement is a plugin fact. Routine discovery never lists a
    # Composio Slack account: Slack reads use the managed binding only.
    assert {:ok, sources} = CommaWeb.RecommendationSources.discover(workspace)
    assert Enum.filter(sources, &(&1["toolkit"] == "slack")) == []
  end

  test "runtime sync excludes an active unsupported Composio account before collection" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-unsupported-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)

    assert {:ok, %{"connected_account_id" => supported_account_id}} =
             SalixWeb.LocalComposioMock.create_connect_link(
               %{},
               "local-auth-config-gmail",
               workspace["default_group_id"]
             )

    assert {:ok, %{"connected_account_id" => unsupported_account_id}} =
             SalixWeb.LocalComposioMock.create_connect_link(
               %{},
               "local-auth-config-jira",
               workspace["default_group_id"]
             )

    assert {:ok, accounts} =
             SalixWeb.LocalComposioMock.list_connected_accounts(
               %{},
               workspace["default_group_id"]
             )

    assert %{"status" => "ACTIVE", "toolkit" => %{"slug" => "jira"}} =
             Enum.find(accounts, &(&1["id"] == unsupported_account_id))

    assert {:ok, _envelope} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert Enum.any?(profile.sources, &(&1["connectionId"] == supported_account_id))
    refute Enum.any?(profile.sources, &(&1["connectionId"] == unsupported_account_id))

    assert {:ok, envelope} = Recommendations.get(user, %{}, workspace["id"], "UTC")

    refute Enum.any?(
             envelope["settings"]["sources"],
             &(&1["connectionId"] == unsupported_account_id)
           )

    assert {:ok, %{facts: facts, failures: failures}} =
             RecommendationSourceCollector.collect(workspace, profile.sources,
               member_user_id: user["id"]
             )

    assert Enum.any?(facts, &(&1["sourceId"] == supported_account_id))

    refute Enum.any?(
             facts ++ failures,
             &(&1["sourceId"] == unsupported_account_id)
           )
  end

  test "switching out of the local mock invalidates its snapshot and active run" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-switch-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    assert {:ok, _plugin} = Comma.Plugins.install(user, %{}, workspace["id"], "slack")
    assert {:ok, _envelope} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert :ok = RecommendationRuntime.sync_sources(profile.id)

    assert {:ok, %{run: run}} =
             Recommendations.request_refresh(user, %{}, workspace["id"], "manual")

    assert {:ok, %{enabled: false}} = SalixWeb.LocalOAuthMock.set_enabled(false)
    assert :ok = RecommendationRuntime.reset_for_mode_change(user, %{}, workspace)

    assert {:ok, switched} = Recommendations.get(user, %{}, workspace["id"], "UTC")
    assert switched["state"] == "empty"
    assert switched["snapshot"] == nil
    assert switched["settings"]["sources"] == []

    assert {:ok, %{run: stored_run}} = Recommendations.run_context(run["id"])
    assert stored_run.status == "superseded"
  end

  test "link previews read through the local Composio mock with production argument names" do
    enable_local_recommendation_mock!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-preview-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    group_id = workspace["default_group_id"]

    source = fn toolkit ->
      %{
        "appId" => toolkit,
        "appName" => String.capitalize(toolkit),
        "connectionId" => "local-#{group_id}-#{toolkit}",
        "enabled" => true,
        "kind" => "composio",
        "toolkit" => toolkit
      }
    end

    # Materialize the group's local accounts, exactly like connecting them.
    assert {:ok, _accounts} = SalixWeb.LocalComposioMock.list_connected_accounts(%{}, group_id)

    # Each hover read crosses the real preview module into the local mock, so
    # an argument-name drift between the production call and the provider
    # contract the mock enforces (e.g. row_id vs page_id) fails here.
    [notion_page] = SalixWeb.LocalProviderFixtures.notion_pages_data()["values"]

    assert {:ok, %{"kind" => "notion_page", "title" => "Q3 plan"}} =
             authorized_preview(
               workspace,
               [source.("notion")],
               notion_page["url"],
               nil
             )

    assert {:ok, %{"kind" => "github_pull_request", "state" => "merged", "number" => 845}} =
             authorized_preview(
               workspace,
               [source.("github")],
               "https://github.com/AFK-surf/Comma/pull/845",
               nil
             )

    assert {:ok,
            %{
              "kind" => "linear_issue",
              "identifier" => "COMMA-143",
              "title" => "Fix onboarding crash on first launch"
            }} =
             authorized_preview(
               workspace,
               [source.("linear")],
               "https://linear.app/comma/issue/COMMA-143",
               nil
             )

    event = SalixWeb.LocalProviderFixtures.calendar_event("evt123")

    assert {:ok,
            %{
              "kind" => "google_calendar_event",
              "title" => "Launch review",
              "startsAt" => starts_at
            }} =
             authorized_preview(
               workspace,
               [source.("googlecalendar")],
               event["htmlLink"],
               nil
             )

    assert is_integer(starts_at)
  end

  defp enable_local_recommendation_mock! do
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
  defp configure_local_llm!(protocol \\ "chat_completions"),
    do: configure_platform_llm!("gpt-local-dev", protocol, "http://llm-mock:23123")

  defp configure_platform_llm!(model, protocol, base_url) do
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

  defp disable_proactive_direct_home! do
    prev = SystemsRuntime.get_env(:comma_web, :proactive_direct_home_enabled)
    SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, false)

    on_exit(fn ->
      restore_env(:comma_web, :proactive_direct_home_enabled, prev)
    end)
  end

  # The owner's managed Slack source in member mode, with a recorded
  # baseline. Each collection only records the pool; the proactive consumer
  # runs when the test says.
  defp withdrawal_fixture! do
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
  defp connect_slack!(user, workspace) do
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
  defp disconnect_slack!(user, workspace) do
    assert {:ok, _} = CommaWeb.PluginConnections.uninstall(user, %{}, workspace["id"], "slack")
  end

  # The built-in GitHub plugin's managed authorization through the local OAuth
  # mock, like connect_slack!/2.
  defp connect_github!(user, workspace) do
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
  defp member_github_http!(state) do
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
  defp connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id) do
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

  defp use_member_slack! do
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

  defp member_slack_http! do
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()
    Req.Test.stub(MemberSlack, &MemberSlack.call/1)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, MemberSlack}
    )

    on_exit(fn -> restore_env(:comma_web, :recommendation_oauth_http_options, previous) end)
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defmodule OutlookPreviewClient do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :outlook_preview_fixture)
      state = if fixture[:rebind], do: "INACTIVE", else: "ACTIVE"

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.group,
         "toolkit" => %{"slug" => "outlook"},
         "status" => state
       }}
    end

    def create_proxy_session(_settings, _group, _id, "outlook", _opts),
      do: {:ok, "outlook-preview"}

    def delete_proxy_session(_settings, "outlook-preview"), do: :ok

    def proxy_execute(_settings, "outlook-preview", %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :outlook_preview_fixture)

      data =
        cond do
          String.ends_with?(endpoint, "/me?$select=id") ->
            %{"id" => fixture.provider_user}

          String.contains?(endpoint, "/me/messages/") ->
            %{
              "id" => fixture.message,
              "webLink" => fixture.url,
              "subject" => "Private mail",
              "bodyPreview" => "Review it"
            }

          String.contains?(endpoint, "/me/events/") ->
            %{
              "id" => fixture.event,
              "webLink" => fixture.url,
              "subject" => "Private event",
              "start" => %{"dateTime" => "2026-10-06T09:00:00.0000000", "timeZone" => "UTC"}
            }
        end

      if fixture[:rebind_during_read] == true and
           not String.ends_with?(endpoint, "/me?$select=id"),
         do:
           SystemsRuntime.put_env(
             :comma_web,
             :outlook_preview_fixture,
             Map.put(fixture, :rebind, true)
           )

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  test "collected Outlook mail and event use exact URL/id/account; rebind and other links fail closed" do
    {user, workspace, profile, _token} = generation_fixture!()
    account = "ca-outlook-preview"
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "outlook", account)
    consent = consented(workspace["id"], user["id"], "outlook")

    profile =
      profile
      |> Ecto.Changeset.change(%{
        relevance_mode: "member",
        sources: [
          %{
            "appId" => "outlook",
            "toolkit" => "outlook",
            "kind" => "composio",
            "enabled" => true,
            "connectionId" => account
          }
        ]
      })
      |> Comma.Repo.update!()

    subject =
      Map.merge(consent, %{
        "user_id" => user["id"],
        "toolkit" => "outlook",
        "provider_user_id" => "graph-owner"
      })

    urls = [
      {"message", "https://outlook.office.com/mail/id/AAMk1", %{"messageId" => "AAMk1"}},
      {"event", "https://outlook.office.com/calendar/item/AAEv1", %{"eventId" => "AAEv1"}}
    ]

    keys =
      Enum.map(urls, fn {_, url, _} -> Base.encode16(:crypto.hash(:sha256, url), case: :lower) end)

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: account,
      toolkit: "outlook",
      subject: subject,
      current_keys: keys,
      collected_at: now,
      attempted_at: now
    })

    for {{_, url, ids}, key} <- Enum.zip(urls, keys) do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: account,
        item_key: key,
        toolkit: "outlook",
        url: url,
        provider_ids: ids,
        fingerprint: key,
        first_seen_at: now,
        changed_at: now,
        last_seen_at: now
      })
    end

    old_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    old_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, OutlookPreviewClient)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, OutlookPreviewClient)

    on_exit(fn ->
      restore_env(:salix_web, :composio_client_mod, old_client)
      restore_env(:salix_web, :composio_settings_mod, old_settings)
      SystemsRuntime.delete_env(:comma_web, :outlook_preview_fixture)
    end)

    for {kind, url, _ids} <- urls do
      fixture = %{
        group: workspace["default_group_id"],
        provider_user: "graph-owner",
        url: url,
        message: "AAMk1",
        event: "AAEv1"
      }

      SystemsRuntime.put_env(:comma_web, :outlook_preview_fixture, fixture)

      assert {:ok, %{"kind" => card_kind, "href" => ^url}} =
               CommaWeb.RecommendationOutlookPreview.preview(workspace, user["id"], url, account)

      assert card_kind == "outlook_" <> kind

      # Graph's zoneless UTC string becomes epoch milliseconds, like Google Calendar.
      assert {:ok, %{"startsAt" => starts_at}} =
               CommaWeb.RecommendationOutlookPreview.preview(workspace, user["id"], url, account)

      assert starts_at ==
               if(kind == "event",
                 do: DateTime.to_unix(~U[2026-10-06 09:00:00Z], :millisecond),
                 else: nil
               )

      assert {:error, :not_found} =
               CommaWeb.RecommendationOutlookPreview.preview(
                 workspace,
                 user["id"],
                 url <> "?uncollected=true",
                 account
               )

      assert {:error, :not_found} =
               CommaWeb.RecommendationOutlookPreview.preview(
                 workspace,
                 user["id"],
                 url,
                 "other-account"
               )

      SystemsRuntime.put_env(
        :comma_web,
        :outlook_preview_fixture,
        Map.put(fixture, :rebind_during_read, true)
      )

      assert {:error, :not_found} =
               CommaWeb.RecommendationOutlookPreview.preview(
                 workspace,
                 user["id"],
                 url,
                 account
               )
    end
  end

  defmodule MultiMailPreviewClient do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :multi_mail_preview_fixture)
      account = Map.fetch!(fixture.accounts, id)

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.group,
         "toolkit" => %{"slug" => account.toolkit},
         "status" => Map.get(account, :status, "ACTIVE")
       }}
    end

    def create_proxy_session(_settings, _group, id, toolkit, _opts),
      do: {:ok, "#{toolkit}:#{id}"}

    def delete_proxy_session(_settings, _session), do: :ok

    def proxy_execute(_settings, session, %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :multi_mail_preview_fixture)
      [toolkit, id] = String.split(session, ":", parts: 2)
      account = Map.fetch!(fixture.accounts, id)

      data =
        case toolkit do
          "gmail" ->
            cond do
              String.ends_with?(endpoint, "/profile") ->
                %{"emailAddress" => account.mailbox}

              String.contains?(endpoint, "/messages/") ->
                %{
                  "id" => account.message_id,
                  "internalDate" => "1700000000000",
                  "snippet" => "Account #{id} snippet",
                  "payload" => %{
                    "headers" => [
                      %{"name" => "Subject", "value" => "Mail from #{id}"},
                      %{"name" => "From", "value" => "Sender <sender@example.com>"},
                      %{"name" => "To", "value" => account.mailbox}
                    ],
                    "mimeType" => "text/plain",
                    "body" => %{
                      "data" => Base.url_encode64("Body for #{id}", padding: false)
                    }
                  }
                }
            end

          "outlook" ->
            cond do
              String.ends_with?(endpoint, "/me?$select=id") ->
                %{"id" => account.provider_user}

              String.contains?(endpoint, "/me/messages/") ->
                %{
                  "id" => account.message_id,
                  "webLink" => account.url,
                  "subject" => "Outlook mail from #{id}",
                  "bodyPreview" => "Outlook body for #{id}"
                }
            end
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  test "multi-account Gmail and Outlook previews resolve unique URL without source_id and fail closed on mismatch or ambiguity" do
    {user, workspace, profile, _token} = generation_fixture!()

    gmail_work = "ca-gmail-work"
    gmail_personal = "ca-gmail-personal"
    outlook_a = "ca-outlook-a"
    outlook_b = "ca-outlook-b"

    for {toolkit, id} <- [
          {"gmail", gmail_work},
          {"gmail", gmail_personal},
          {"outlook", outlook_a},
          {"outlook", outlook_b}
        ] do
      {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], toolkit, id)
    end

    profile =
      profile
      |> Ecto.Changeset.change(%{
        relevance_mode: "member",
        sources:
          for {toolkit, id} <- [
                {"gmail", gmail_work},
                {"gmail", gmail_personal},
                {"outlook", outlook_a},
                {"outlook", outlook_b}
              ] do
            %{
              "appId" => toolkit,
              "toolkit" => toolkit,
              "kind" => "composio",
              "enabled" => true,
              "connectionId" => id
            }
          end
      })
      |> Comma.Repo.update!()

    now = SystemsClock.utc_now()
    url_gmail_work = "https://mail.google.com/mail/?authuser=work%40example.com#inbox/msg-work"

    url_gmail_personal =
      "https://mail.google.com/mail/?authuser=personal%40example.com#inbox/msg-personal"

    url_gmail_dup = "https://mail.google.com/mail/?authuser=shared%40example.com#inbox/msg-dup"
    url_outlook_a = "https://outlook.office.com/mail/id/AAMk-a"
    url_outlook_b = "https://outlook.office.com/mail/id/AAMk-b"
    url_outlook_dup = "https://outlook.office.com/mail/id/AAMk-dup"

    insert_source = fn toolkit, id, extra_subject, items ->
      binding = Comma.MemberSourceConsents.binding(workspace["id"], user["id"], toolkit, id)

      subject =
        Map.merge(
          binding,
          Map.merge(%{"user_id" => user["id"], "toolkit" => toolkit}, extra_subject)
        )

      keys =
        Enum.map(items, fn {url, _ids} ->
          Base.encode16(:crypto.hash(:sha256, url), case: :lower)
        end)

      Comma.Repo.insert!(%Comma.Data.MemberSourceState{
        profile_id: profile.id,
        source_id: id,
        toolkit: toolkit,
        subject: subject,
        current_keys: keys,
        collected_at: now,
        attempted_at: now
      })

      for {{url, ids}, key} <- Enum.zip(items, keys) do
        Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
          profile_id: profile.id,
          source_id: id,
          item_key: key,
          toolkit: toolkit,
          url: url,
          provider_ids: ids,
          fingerprint: key,
          first_seen_at: now,
          changed_at: now,
          last_seen_at: now
        })
      end
    end

    insert_source.("gmail", gmail_work, %{"provider_mailbox" => "work@example.com"}, [
      {url_gmail_work, %{"messageId" => "msg-work"}},
      {url_gmail_dup, %{"messageId" => "msg-dup"}}
    ])

    insert_source.("gmail", gmail_personal, %{"provider_mailbox" => "personal@example.com"}, [
      {url_gmail_personal, %{"messageId" => "msg-personal"}},
      {url_gmail_dup, %{"messageId" => "msg-dup"}}
    ])

    insert_source.("outlook", outlook_a, %{"provider_user_id" => "graph-a"}, [
      {url_outlook_a, %{"messageId" => "AAMk-a"}},
      {url_outlook_dup, %{"messageId" => "AAMk-dup"}}
    ])

    insert_source.("outlook", outlook_b, %{"provider_user_id" => "graph-b"}, [
      {url_outlook_b, %{"messageId" => "AAMk-b"}},
      {url_outlook_dup, %{"messageId" => "AAMk-dup"}}
    ])

    old_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    old_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, MultiMailPreviewClient)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, MultiMailPreviewClient)

    on_exit(fn ->
      restore_env(:salix_web, :composio_client_mod, old_client)
      restore_env(:salix_web, :composio_settings_mod, old_settings)
      SystemsRuntime.delete_env(:comma_web, :multi_mail_preview_fixture)
    end)

    fixture = %{
      group: workspace["default_group_id"],
      accounts: %{
        gmail_work => %{
          toolkit: "gmail",
          mailbox: "work@example.com",
          message_id: "msg-work"
        },
        gmail_personal => %{
          toolkit: "gmail",
          mailbox: "personal@example.com",
          message_id: "msg-personal"
        },
        outlook_a => %{
          toolkit: "outlook",
          provider_user: "graph-a",
          message_id: "AAMk-a",
          url: url_outlook_a
        },
        outlook_b => %{
          toolkit: "outlook",
          provider_user: "graph-b",
          message_id: "AAMk-b",
          url: url_outlook_b
        }
      }
    }

    SystemsRuntime.put_env(:comma_web, :multi_mail_preview_fixture, fixture)

    # Multi-account Gmail preview succeeds when source_id is nil or empty,
    # and bounds member_source_consents queries instead of fanning out per mailbox.
    for omitted <- [nil, ""] do
      counter = start_supervised!({Agent, fn -> 0 end}, id: {:consent_queries, omitted})
      handler_id = {:multi_mail_preview_consent_queries, omitted, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:comma, :repo, :query],
          fn _event, _measurements, metadata, agent ->
            if is_binary(metadata[:query]) and metadata[:query] =~ "member_source_consents" do
              Agent.update(agent, &(&1 + 1))
            end
          end,
          counter
        )

      try do
        assert {:ok,
                %{
                  "kind" => "gmail_message",
                  "href" => ^url_gmail_personal,
                  "title" => "Mail from ca-gmail-personal",
                  "body" => "Body for ca-gmail-personal"
                }} =
                 CommaWeb.RecommendationGmailPreview.preview(
                   workspace,
                   user["id"],
                   url_gmail_personal,
                   omitted
                 )
      after
        :telemetry.detach(handler_id)
      end

      # 1 batch toolkit_bindings read + 1 post-fetch binding recheck (no per-mailbox fan-out).
      assert Agent.get(counter, & &1) <= 2
    end

    # Explicit matching source_id succeeds; explicit wrong source_id fails closed.
    assert {:ok, %{"title" => "Mail from ca-gmail-personal"}} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               gmail_personal
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               gmail_work
             )

    # Ambiguous URL present in two Gmail accounts fails closed when source_id is omitted.
    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_dup,
               nil
             )

    # Multi-account Outlook preview succeeds when source_id is omitted and fails closed on ambiguity.
    assert {:ok,
            %{
              "kind" => "outlook_message",
              "href" => ^url_outlook_b,
              "title" => "Outlook mail from ca-outlook-b"
            }} =
             CommaWeb.RecommendationOutlookPreview.preview(
               workspace,
               user["id"],
               url_outlook_b,
               ""
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationOutlookPreview.preview(
               workspace,
               user["id"],
               url_outlook_dup,
               nil
             )

    # Rebound Gmail mailbox fails closed because provider_mailbox is verified against /profile.
    mismatched_fixture =
      put_in(fixture, [:accounts, gmail_personal, :mailbox], "other@example.com")

    SystemsRuntime.put_env(:comma_web, :multi_mail_preview_fixture, mismatched_fixture)

    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               nil
             )

    # Revoking consent fails closed even when another Gmail account remains connected.
    SystemsRuntime.put_env(:comma_web, :multi_mail_preview_fixture, fixture)
    Comma.MemberSourceConsents.forget_connection(workspace["id"], gmail_personal)

    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               nil
             )
  end

  defmodule PregateDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, {owner, choice, prob}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      SystemsRuntime.Proc.send(owner, {:jev_pregate_request, request})

      answers =
        if choice == "quiet" do
          %{
            "gate" => %{
              "type" => "choice",
              "choice" => "quiet",
              "confidence" => prob,
              "probabilities" => %{
                "quiet" => prob,
                "escalate" => Float.round(1.0 - prob, 4)
              }
            },
            "role" => %{
              "type" => "choice",
              "choice" => "reference",
              "confidence" => prob,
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
              "confidence" => prob,
              "probabilities" => %{
                "interrupt" => 0.01,
                "ask" => 0.01,
                "signal" => 0.01,
                "briefing" => 0.92,
                "resolved" => 0.04,
                "unclear" => 0.01
              }
            },
            "already_handled" => %{
              "type" => "noul",
              "noul" => 0.05
            }
          }
        else
          %{
            "gate" => %{
              "type" => "choice",
              "choice" => choice,
              "confidence" => prob,
              "probabilities" => %{
                "quiet" => Float.round(1.0 - prob, 4),
                "escalate" => prob
              }
            },
            "role" => %{
              "type" => "choice",
              "choice" => "act",
              "confidence" => prob,
              "probabilities" => %{
                "act" => 0.96,
                "waiting" => 0.01,
                "calendar" => 0.01,
                "someday" => 0.01,
                "reference" => 0.01
              }
            },
            "decision" => %{
              "type" => "choice",
              "choice" => "interrupt",
              "confidence" => prob,
              "probabilities" => %{
                "interrupt" => 0.90,
                "ask" => 0.02,
                "signal" => 0.02,
                "briefing" => 0.02,
                "resolved" => 0.02,
                "unclear" => 0.02
              }
            },
            "already_handled" => %{
              "type" => "noul",
              "noul" => 0.05
            }
          }
        end

      response = %{
        "model" => "fixture",
        "answers" => answers,
        "usage" => %{"input_tokens" => 8, "output_tokens" => 1}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end
  end

  test "ProactiveCheck defers ordinary interrupts during active meetings and lets reserve codes through" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]
    now = SystemsClock.utc_now()
    meeting_start = DateTime.add(now, -10 * 60, :second) |> DateTime.to_iso8601()
    meeting_end = DateTime.add(now, 30 * 60, :second) |> DateTime.to_iso8601()
    meeting_end_ms = DateTime.add(now, 30 * 60, :second) |> DateTime.to_unix(:millisecond)

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "cal_src",
      toolkit: "googlecalendar",
      current_keys: ["cal:active-meeting"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:ordinary-review", "gmail:reserve-otp"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      profile_id: profile.id,
      source_id: "cal_src",
      toolkit: "googlecalendar",
      item_key: "cal:active-meeting",
      title: "Architecture review",
      excerpt: "Sync",
      url: "https://calendar.google.com/event?eid=active",
      facts: %{"start" => meeting_start, "end" => meeting_end},
      context: %{"status" => "confirmed"},
      fingerprint: "fp-cal-active",
      baseline: true,
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    ordinary_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:ordinary-review",
        title: "Please review PR",
        excerpt: "Could you review this pull request when free?",
        url: "https://mail.google.com/mail/u/0/#inbox/ordinary",
        facts: %{"sender" => "alice@example.test"},
        context: %{"text" => "Could you review this pull request when free?"},
        fingerprint: "fp-ordinary-review",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    otp_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:reserve-otp",
        title: "Your login verification code",
        excerpt: "Your verification code is 492811",
        url: "https://mail.google.com/mail/u/0/#inbox/otp",
        facts: %{"sender" => "security@example.test"},
        context: %{"text" => "Your verification code is 492811"},
        fingerprint: "fp-reserve-otp",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    ordinary = Comma.Repo.get!(Comma.Data.MemberSourceItem, ordinary_item.id)
    assert ordinary.attention["outcome"] == "deferred"
    assert ordinary.attention["reason"] == "in_meeting"
    assert ordinary.attention["next_at"] >= meeting_end_ms

    otp = Comma.Repo.get!(Comma.Data.MemberSourceItem, otp_item.id)
    assert otp.attention["outcome"] == "routed"
    assert user["id"] == profile.user_id
    assert is_binary(workspace["id"])

    # A scheduled wakeup job is enqueued for the deferred ordinary item without
    # conflicting with regular ProactiveCheck.enqueue/1 calls.
    assert_enqueued(
      worker: CommaWeb.ProactiveCheck,
      args: %{"profile_id" => profile.id, "wakeup" => true}
    )

    assert {:ok, %Oban.Job{args: %{"profile_id" => regular_pid}}} =
             CommaWeb.ProactiveCheck.enqueue(profile.id)

    assert regular_pid == profile.id
  end

  test "ProactiveCheck delivers back-to-back meeting_prep through independent prep pool during active meetings even when signal is closed" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    group = workspace["default_group_id"]
    owner = user["id"]
    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    router_ctx = %{
      agent_id: workspace["router_agent_id"],
      session_id: nil,
      tenant_id: workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => owner,
           "source_actor_type" => "user"
         }, nil}
    }

    # Close the signal notification pool via the real present + notify path.
    sig_key = SalixIM.MailInteraction.key("internal", "prior-signal-1")

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
               "action" => "present",
               "automatic" => true,
               "urgency" => "normal",
               "pool" => "signal",
               "assessment" => %{"role" => "reference", "signal" => true, "code" => false},
               "key" => sig_key,
               "request_id" => "sig-present-1",
               "account_id" => "internal",
               "thread_id" => "prior-signal-1",
               "message_id" => "m1",
               "subject" => "Prior insight",
               "text" => "Prior insight"
             })

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{"action" => "notify", "key" => sig_key, "request_id" => "sig-notify-1"},
               router_ctx
             )

    # Active meeting right now (back-to-back with the upcoming meeting starting in 20 min).
    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "cal_prep_src",
      toolkit: "googlecalendar",
      current_keys: ["cal:current-meeting", "cal:next-meeting"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      profile_id: profile.id,
      source_id: "cal_prep_src",
      toolkit: "googlecalendar",
      item_key: "cal:current-meeting",
      title: "Current Standup",
      excerpt: "In progress",
      url: "https://calendar.google.com/event?eid=current",
      facts: %{
        "start" => DateTime.add(now, -10 * 60, :second) |> DateTime.to_iso8601(),
        "end" => DateTime.add(now, 20 * 60, :second) |> DateTime.to_iso8601(),
        "attendeeCount" => 3
      },
      context: %{"status" => "confirmed"},
      fingerprint: "fp-cal-current",
      baseline: true,
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    upcoming_start_ms = DateTime.add(now, 20 * 60, :second) |> DateTime.to_unix(:millisecond)

    upcoming_row =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: "cal_prep_src",
        toolkit: "googlecalendar",
        item_key: "cal:next-meeting",
        title: "Technical Design Meeting",
        excerpt: "Review PR #6906 rollout",
        url: "https://calendar.google.com/event?eid=next-tech",
        facts: %{
          "start" =>
            DateTime.from_unix!(upcoming_start_ms, :millisecond) |> DateTime.to_iso8601(),
          "end" =>
            DateTime.from_unix!(upcoming_start_ms + 30 * 60_000, :millisecond)
            |> DateTime.to_iso8601(),
          "attendeeCount" => 4,
          "attendeesSummary" => "Alice <alice@example.test>"
        },
        context: %{"status" => "confirmed", "attendeeCount" => 4},
        fingerprint: "fp-cal-next",
        baseline: true,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    # The T-35 wake and the delivery commit both run during local night.
    profile = Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: night_zone(now)))

    assert Comma.MemberSourceItems.next_wakeup_at(profile.id, now_ms - 20 * 60_000) ==
             upcoming_start_ms - 35 * 60_000

    [prep_cand] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)

    assert {:ok, {:handoff, prep_item, prep_msg}} =
             CommaWeb.ProactiveCheck.decide(
               %{
                 "id" => prep_cand["id"],
                 "decision" => "signal",
                 "role" => "reference",
                 "link" => "portrait",
                 "cost" => "",
                 "due" => nil,
                 "reversible" => true,
                 "repeats" => false,
                 "code" => false,
                 "reason" => "Upcoming Technical Design Meeting has active rollout context.",
                 "message" => "Technical Design Meeting starts in 20 minutes — review PR #6906."
               },
               prep_cand,
               now,
               []
             )

    assert prep_item["assessment"]["prep"] == true

    {:ok, conv_now} = SalixIM.Conversations.get_group_conversation_record(group, home)

    assert {:ok, :routed} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv_now,
               [{prep_cand, {:ok, {:handoff, prep_item, prep_msg}}}],
               now_ms
             )

    # Prep routed cleanly despite active meeting, marking prep_start_ms and pool "prep".
    refreshed_row = Comma.Repo.get!(Comma.Data.MemberSourceItem, upcoming_row.id)
    assert refreshed_row.attention["prep_start_ms"] == upcoming_start_ms

    {:ok, conv_after} = SalixIM.Conversations.get_group_conversation_record(group, home)

    assert Enum.any?(SalixIM.MailInteraction.entries(conv_after), fn {_k, v} ->
             v["pool"] == "prep"
           end)
  end

  test "ProactiveCheck coalesces automated github-run bursts into one screened matter" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gh_source = Enum.find(profile.sources, &(&1["toolkit"] == "github")) || hd(profile.sources)
    gh_source_id = gh_source["connectionId"]
    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: gh_source_id,
      toolkit: "github",
      current_keys: Enum.map(1..4, &"gh:run-#{&1}"),
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    for n <- 1..4 do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: gh_source_id,
        toolkit: "github",
        item_key: "gh:run-#{n}",
        title: "CI workflow run ##{100 + n} failed on main",
        excerpt: "Workflow run failed for commit abcdef#{n}",
        url: "https://github.com/AFK-surf/Cue/actions/runs/#{9000 + n}",
        facts: %{"sender" => "github-actions[bot]"},
        context: %{"text" => "Workflow run failed"},
        fingerprint: "fp-gh-burst-#{n}",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })
    end

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_requests =
      Enum.filter(after_requests, fn {messages, _tools, _opts} ->
        input = Jason.decode!(List.last(messages).content)
        Map.has_key?(input["contentSchema"]["properties"], "decision")
      end)

    assert length(screen_requests) == 1
    [{messages, _tools, _opts}] = screen_requests
    %{"candidates" => [candidate]} = Jason.decode!(List.last(messages).content)
    assert candidate["burstCount"] == 4
  end

  test "ProactiveCheck pre-gates passive noise via Decide while bypassing direct mentions and codes" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]
    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)

    base =
      SalixIM.TestSupport.BanditServer.serve_plug!(
        PregateDecidePlug,
        {SystemsRuntime.Proc.self(), "quiet", 0.96}
      )

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    on_exit(fn -> restore_env(:salix_agent, :decide, prev_decide) end)

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:newsletter-1", "slack:mention-1"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    newsletter_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:newsletter-1",
        title: "Weekly product digest",
        excerpt: "Here is what shipped this week.",
        url: "https://mail.google.com/mail/u/0/#inbox/news1",
        facts: %{"sender" => "digest@example.test"},
        context: %{"text" => "Here is what shipped this week."},
        fingerprint: "fp-newsletter-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    mention_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "slack",
        item_key: "slack:mention-1",
        title: "Direct mention",
        excerpt: "Can you review the deployment plan?",
        url: "https://team.slack.com/archives/C1/p1795020000000100",
        relationship: "mentioned_you",
        facts: %{"memberRelation" => "mentioned_you"},
        context: %{"text" => "Can you review the deployment plan?"},
        fingerprint: "fp-mention-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    assert_received {:jev_pregate_request, %{"state" => %{"title" => "Weekly product digest"}}}
    refute_received {:jev_pregate_request, %{"state" => %{"title" => "Direct mention"}}}

    newsletter = Comma.Repo.get!(Comma.Data.MemberSourceItem, newsletter_item.id)
    assert newsletter.attention["outcome"] == "quiet"
    assert newsletter.attention["decision"] == "briefing"
    refute Map.has_key?(newsletter.attention, "weak_signal_bp")

    mention = Comma.Repo.get!(Comma.Data.MemberSourceItem, mention_item.id)
    assert mention.attention["outcome"] == "routed"

    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_titles =
      for {messages, _tools, _opts} <- after_requests,
          input = Jason.decode!(List.last(messages).content),
          Map.has_key?(input["contentSchema"]["properties"], "decision"),
          cand <- input["candidates"] || [],
          do: cand["title"]

    assert screen_titles == ["Direct mention"]
  end

  defmodule OtpFastPathDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, {owner, scores}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      questions = request["questions"] || %{}
      title = get_in(request, ["state", "title"]) || ""
      SystemsRuntime.Proc.send(owner, {:otp_decide_request, Map.keys(questions), title})

      answers =
        cond do
          Map.has_key?(questions, "active_login_code") ->
            prob = Map.get(scores, title, 0.05)
            %{"active_login_code" => %{"type" => "noul", "noul" => prob}}

          true ->
            %{
              "gate" => %{
                "type" => "choice",
                "choice" => "escalate",
                "confidence" => 0.9,
                "probabilities" => %{"quiet" => 0.1, "escalate" => 0.9}
              },
              "role" => %{
                "type" => "choice",
                "choice" => "act",
                "confidence" => 0.9,
                "probabilities" => %{
                  "act" => 0.9,
                  "waiting" => 0.02,
                  "calendar" => 0.02,
                  "someday" => 0.03,
                  "reference" => 0.03
                }
              },
              "decision" => %{
                "type" => "choice",
                "choice" => "interrupt",
                "confidence" => 0.9,
                "probabilities" => %{
                  "interrupt" => 0.9,
                  "ask" => 0.02,
                  "signal" => 0.02,
                  "briefing" => 0.02,
                  "resolved" => 0.02,
                  "unclear" => 0.02
                }
              },
              "already_handled" => %{
                "type" => "noul",
                "noul" => 0.05
              }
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

  test "ProactiveCheck fast-passes fresh single-code OTP via Decide directly to Home while escalating promos and multi-code mail" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]
    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)

    scores = %{
      "Nexitally Login Verification Code" => 0.96,
      "Weekend promo code" => 0.05
    }

    base =
      SalixIM.TestSupport.BanditServer.serve_plug!(
        OtpFastPathDecidePlug,
        {SystemsRuntime.Proc.self(), scores}
      )

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    on_exit(fn -> restore_env(:salix_agent, :decide, prev_decide) end)

    now = SystemsClock.utc_now()
    fresh_ts = DateTime.add(now, -60, :second) |> DateTime.to_iso8601()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:otp-fast-1", "gmail:promo-1", "gmail:multi-code-1"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    otp_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:otp-fast-1",
        title: "Nexitally Login Verification Code",
        excerpt: "Your verification code is: 4756CF",
        url: "https://mail.google.com/mail/u/0/#inbox/otpfast1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{
          "text" =>
            "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF"
        },
        quote: %{"author" => "Nexitally"},
        provider_ids: %{"threadId" => "otp-fast-1", "messageId" => "msg-otp-fast-1"},
        fingerprint: "fp-otp-fast-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    promo_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:promo-1",
        title: "Weekend promo code",
        excerpt: "Use code 202699 for 20% off",
        url: "https://mail.google.com/mail/u/0/#inbox/promo1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{"text" => "sender: Store <promo@store.test>\nUse code 202699 for 20% off."},
        provider_ids: %{"threadId" => "promo-1", "messageId" => "msg-promo-1"},
        fingerprint: "fp-promo-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    multi_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:multi-code-1",
        title: "Backup verification codes",
        excerpt: "Verification code: 123456 or backup code: 654321",
        url: "https://mail.google.com/mail/u/0/#inbox/multi1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{"text" => "Verification code: 123456\nBackup code: 654321"},
        provider_ids: %{"threadId" => "multi-code-1", "messageId" => "msg-multi-1"},
        fingerprint: "fp-multi-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    # Fast-path Decide ran for single-code candidates, NOT for the ambiguous multi-code mail.
    assert_received {:otp_decide_request, ["active_login_code"],
                     "Nexitally Login Verification Code"}

    assert_received {:otp_decide_request, ["active_login_code"], "Weekend promo code"}
    refute_received {:otp_decide_request, ["active_login_code"], "Backup verification codes"}

    # OTP settled as routed via direct_home without ever hitting full screening LLM.
    otp_after = Comma.Repo.get!(Comma.Data.MemberSourceItem, otp_item.id)
    assert otp_after.attention["outcome"] == "routed"
    assert otp_after.attention["pool"] == "code"
    assert otp_after.attention["reason"] =~ "Decide OTP"

    # Promo and multi-code items escalated to full screening LLM instead of fast-passing.
    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_titles =
      for {messages, _tools, _opts} <- after_requests,
          input = Jason.decode!(List.last(messages).content),
          Map.has_key?(input["contentSchema"]["properties"], "decision"),
          cand <- input["candidates"] || [],
          do: cand["title"]

    refute "Nexitally Login Verification Code" in screen_titles
    assert "Weekend promo code" in screen_titles
    assert "Backup verification codes" in screen_titles
    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, promo_item.id).attention != nil
    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, multi_item.id).attention != nil

    # Home received the direct visible message with code + source link, plus no_wake Router context,
    # and code pool spent 1 handoff + 1 notification atomically.
    {:ok, _ws, ctx, home} = CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])
    {:ok, msgs} = SalixIM.Conversations.list_group_conversation_messages(ctx.group_id, home)

    assert Enum.any?(msgs, fn m ->
             m["actor_type"] == "agent" and m["kind"] == "message" and
               Enum.any?(m["content"] || [], fn b ->
                 is_binary(b["text"]) and b["text"] =~ "4756CF" and
                   b["text"] =~ "https://mail.google.com/mail/u/0/#inbox/otpfast1"
               end)
           end)

    assert Enum.any?(msgs, fn m ->
             get_in(m, ["metadata", "event_type"]) == "proactive_code_notified" and
               get_in(m, ["agent_input", :no_wake]) == true
           end)

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

    assert Enum.any?(SalixIM.MailInteraction.entries(conv), fn {_k, v} ->
             v["pool"] == "code" and get_in(v, ["decision", "decision"]) == "notify"
           end)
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

  test "personal Proactive Decide gates pass settlement: \"record\" under a zero-balance meter" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]

    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)
    prev_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_owner = SystemsRuntime.get_env(:comma_web, :record_only_meter_owner)

    on_exit(fn ->
      restore_env(:salix_agent, :decide, prev_decide)
      restore_env(:salix_agent, :llm_metering_mod, prev_meter)
      restore_env(:comma_web, :record_only_meter_owner, prev_owner)
    end)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(RecordSettlementDecidePlug, [])

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    SystemsRuntime.put_env(:comma_web, :record_only_meter_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordOnlyZeroBalanceMeter)

    now = SystemsClock.utc_now()
    fresh_ts = DateTime.add(now, -60, :second) |> DateTime.to_iso8601()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:otp-zero-bal-1", "gmail:noise-zero-bal-1"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    otp_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:otp-zero-bal-1",
        title: "Nexitally Login Verification Code",
        excerpt: "Your verification code is: 4756CF",
        url: "https://mail.google.com/mail/u/0/#inbox/otpzerobal1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{
          "text" =>
            "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF"
        },
        quote: %{"author" => "Nexitally"},
        provider_ids: %{"threadId" => "otp-zero-bal-1", "messageId" => "msg-otp-zero-bal-1"},
        fingerprint: "fp-otp-zero-bal-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    noise_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:noise-zero-bal-1",
        title: "Weekly product digest",
        excerpt: "Here is what shipped this week.",
        url: "https://mail.google.com/mail/u/0/#inbox/noisezerobal1",
        facts: %{"sender" => "digest@example.test"},
        context: %{"text" => "Here is what shipped this week."},
        fingerprint: "fp-noise-zero-bal-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    assert_received {:meter_before, %{entrypoint: "proactive_otp_fastpass", settlement: "record"}}

    assert_received {:meter_before, %{entrypoint: "proactive_pregate", settlement: "record"}}

    otp_after = Comma.Repo.get!(Comma.Data.MemberSourceItem, otp_item.id)
    assert otp_after.attention["outcome"] == "routed"
    assert otp_after.attention["pool"] == "code"
    assert otp_after.attention["reason"] =~ "Decide OTP"

    noise_after = Comma.Repo.get!(Comma.Data.MemberSourceItem, noise_item.id)
    assert noise_after.attention["outcome"] == "quiet"
    assert noise_after.attention["decision"] == "briefing"

    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_titles =
      for {messages, _tools, _opts} <- after_requests,
          input = Jason.decode!(List.last(messages).content),
          Map.has_key?(input["contentSchema"]["properties"], "decision"),
          cand <- input["candidates"] || [],
          do: cand["title"]

    assert screen_titles == []

    decide_ctx = %{
      tenant_id: workspace["salix_tenant_id"],
      group_id: workspace["default_group_id"],
      agent_id: workspace["router_agent_id"],
      session_id: "sess_proactive_record_settlement",
      billing_context: %{"billing_account_id" => "acct_zero_balance_test"}
    }

    otp_matter = %{
      "toolkit" => "gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Nexitally Login Verification Code",
      "excerpt" => "Your verification code is: 4756CF",
      "url" => "https://mail.google.com/mail/u/0/#inbox/otpzerobal2",
      "facts" => %{"messageTimestamp" => fresh_ts},
      "context" => %{
        "text" => "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF"
      }
    }

    assert {:fast_pass, fast_item, message} =
             CommaWeb.ProactiveOtpFastPath.classify_and_build(
               decide_ctx,
               otp_matter,
               "4756CF",
               "en"
             )

    assert fast_item["assessment"]["code"] == true
    assert message =~ "4756CF"

    assert_received {:meter_before, %{entrypoint: "proactive_otp_fastpass", settlement: "record"}}

    signals = [
      %{
        "signal" => "ignored_automatic",
        "bucket" => "gmail",
        "channel" => "digest@example.test",
        "count" => 3,
        "samples" => ["Weekly product digest"]
      }
    ]

    assert [%{"signal" => "ignored_automatic"}] =
             CommaWeb.MemberPortrait.filter_feedback_signals_with_jev(signals, decide_ctx)

    assert_received {:meter_before, %{entrypoint: "portrait_feedback_gate", settlement: "record"}}
  end

  test "a fresh code that reaches its commit too late in the job stays pending for the next check" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))

    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)
    prev_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_owner = SystemsRuntime.get_env(:comma_web, :record_only_meter_owner)

    on_exit(fn ->
      restore_env(:salix_agent, :decide, prev_decide)
      restore_env(:salix_agent, :llm_metering_mod, prev_meter)
      restore_env(:comma_web, :record_only_meter_owner, prev_owner)
    end)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(RecordSettlementDecidePlug, [])

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    SystemsRuntime.put_env(:comma_web, :record_only_meter_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordOnlyZeroBalanceMeter)

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: gmail_source["connectionId"],
      toolkit: "gmail",
      current_keys: ["gmail:otp-late"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    code =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: gmail_source["connectionId"],
        toolkit: "gmail",
        item_key: "gmail:otp-late",
        title: "Example Login Verification Code",
        excerpt: "Your verification code is: 4756CF",
        url: "https://mail.google.com/mail/u/0/#inbox/otplate",
        relationship: "awaiting_your_reply",
        facts: %{
          "messageTimestamp" => DateTime.add(now, -60, :second) |> DateTime.to_iso8601()
        },
        context: %{
          "text" => "sender: Example <no-reply@example.com>\nYour verification code is: 4756CF"
        },
        quote: %{"author" => "Example"},
        provider_ids: %{"threadId" => "otp-late", "messageId" => "msg-otp-late"},
        fingerprint: "fp-otp-late",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    {:ok, workspace, ctx, home} =
      CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])

    check = fn opts, left_ms ->
      deadline_ms = SystemsClock.monotonic_time(:millisecond) + left_ms
      opts = Keyword.put(opts, :job_deadline_ms, deadline_ms)
      result = CommaWeb.ProactiveCheck.consume(workspace, ctx, home, profile, opts)

      {:ok, conversation} =
        SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

      {result, Comma.Repo.reload!(code).attention["outcome"],
       map_size(SalixIM.MailInteraction.entries(conversation))}
    end

    # The dedicated code check and the ordinary one alike.
    assert {{:ok, :deferred}, nil, 0} = check.([otp_only: true], 4_000)
    assert {{:ok, :deferred}, nil, 0} = check.([], 4_000)
    assert Comma.MemberSourceItems.ready_followup_pending?(profile.id)

    assert {{:ok, :routed}, "routed", 1} = check.([otp_only: true], 60_000)
  end

  test "ProactiveCheck.enqueue/1 cools down for 2 hours after a billing-denied cancel and resumes once the cooldown passes" do
    profile_id = SystemsRuntime.Proc.uuid()
    other_profile_id = SystemsRuntime.Proc.uuid()
    now = SystemsClock.utc_now()

    assert {:ok, %Oban.Job{}} = CommaWeb.ProactiveCheck.enqueue(profile_id)
    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id, now)

    # Non-billing cancels (manual cancel with empty errors, or permanent LLM http_401 cancel)
    # must NOT trigger billing cooldown.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -20 * 60, :second),
      errors: []
    }
    |> Comma.Repo.insert!()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -15 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, {:provider_unavailable, \"http_401\", nil}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id, now)

    # Record a recent billing-denied cancelled ProactiveCheck job for `profile_id` (:insufficient_credits).
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -30 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, :insufficient_credits}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id, now)
    assert {:ok, :billing_cooldown} = CommaWeb.ProactiveCheck.enqueue(profile_id)

    # Other profiles remain unaffected, and cooldown lifts after 2 hours.
    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(other_profile_id, now)

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile_id,
             DateTime.add(now, 2 * 60 * 60, :second)
           )
  end

  test "ProactiveCheck cools down for 2 hours after provider failure cancels or discards, and OpenThreads cools down 2h on billing and 24h on permanent provider or source cancels" do
    now = SystemsClock.utc_now()
    pc_profile = SystemsRuntime.Proc.uuid()
    pc_discard_profile = SystemsRuntime.Proc.uuid()
    ot_billing_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}
    ot_perm_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}
    ot_source_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}
    healthy_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}

    # Manual cancels with empty errors do not trigger cooldown on either worker.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => pc_profile},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -10 * 60, :second),
      errors: []
    }
    |> Comma.Repo.insert!()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => healthy_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -10 * 60, :second),
      errors: []
    }
    |> Comma.Repo.insert!()

    refute CommaWeb.ProactiveCheck.provider_cooldown_active?(pc_profile, now)
    refute CommaWeb.OpenThreads.cancel_cooldown_active?(healthy_profile.id, now)

    # Cancelled permanent_provider_error triggers 2h provider cooldown on ProactiveCheck.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => pc_profile},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -30 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, {:model_error, \"permanent_provider_error\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.provider_cooldown_active?(pc_profile, now)
    assert {:ok, :provider_cooldown} = CommaWeb.ProactiveCheck.enqueue(pc_profile)

    refute CommaWeb.ProactiveCheck.provider_cooldown_active?(
             pc_profile,
             DateTime.add(now, 2 * 60 * 60, :second)
           )

    # Discarded transport_error also triggers 2h provider cooldown on ProactiveCheck.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => pc_discard_profile},
      state: "discarded",
      discarded_at: DateTime.add(now, -20 * 60, :second),
      errors: [
        %{
          "attempt" => 3,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:error, {:model_error, \"transport_error\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.provider_cooldown_active?(pc_discard_profile, now)
    assert {:ok, :provider_cooldown} = CommaWeb.ProactiveCheck.enqueue(pc_discard_profile)
    refute CommaWeb.ProactiveCheck.provider_cooldown_active?(healthy_profile.id, now)

    # OpenThreads billing cancel cools down for 2 hours (not 24 hours).
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => ot_billing_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -30 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.OpenThreads failed with {:cancel, :insufficient_credits}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.OpenThreads.cancel_cooldown_active?(ot_billing_profile.id, now)
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(ot_billing_profile)

    refute CommaWeb.OpenThreads.cancel_cooldown_active?(
             ot_billing_profile.id,
             DateTime.add(now, 2 * 60 * 60, :second)
           )

    # OpenThreads permanent_provider_error and missing_scope cancels cool down for 24 hours.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => ot_perm_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -3 * 60 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.OpenThreads failed with {:cancel, {:model_error, \"permanent_provider_error\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => ot_source_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -3 * 60 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.OpenThreads failed with {:cancel, {:member_provider_error, \"missing_scope\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.OpenThreads.cancel_cooldown_active?(ot_perm_profile.id, now)
    assert CommaWeb.OpenThreads.cancel_cooldown_active?(ot_source_profile.id, now)
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(ot_perm_profile)
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(ot_source_profile)

    refute CommaWeb.OpenThreads.cancel_cooldown_active?(
             ot_perm_profile.id,
             DateTime.add(now, 22 * 60 * 60, :second)
           )

    refute CommaWeb.OpenThreads.cancel_cooldown_active?(
             ot_source_profile.id,
             DateTime.add(now, 22 * 60 * 60, :second)
           )
  end

  test "zero-source MemberSourceIngest skips notebook/open_threads/check churn and empty MemberPortrait skips LLM" do
    {user, workspace, profile, _token} = generation_fixture!()

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(sources: [], relevance_mode: "member")
      |> Comma.Repo.update()

    refute Comma.MemberSourceItems.has_pooled_data?(profile.id)

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    assert_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    refute_enqueued(worker: CommaWeb.ProactiveNotebook)
    refute_enqueued(worker: CommaWeb.OpenThreads)
    refute_enqueued(worker: CommaWeb.ProactiveCheck)

    asked_before = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})
    assert length(DraftLLM.requests()) == asked_before
  end

  defmodule ExpiredComposioStub do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :expired_composio_fixture)

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.user_id,
         "toolkit" => %{"slug" => fixture.toolkit},
         "status" => fixture.status
       }}
    end

    def create_proxy_session(_settings, _group, _id, _toolkit, _opts),
      do: {:error, :composio_proxy_session_rejected}

    def delete_proxy_session(_settings, _session), do: :ok
  end

  test "expired owned Composio account classifies as reconnect while scheduled Routine respects billing cooldown" do
    {user, workspace, profile, _token} = generation_fixture!()
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    assert is_map(gmail_source)

    {:ok, :ok} =
      Comma.MemberSourceConsents.record(
        user,
        %{},
        workspace["id"],
        "gmail",
        gmail_source["connectionId"]
      )

    prev_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    prev_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    prev_fixture = SystemsRuntime.get_env(:comma_web, :expired_composio_fixture)

    on_exit(fn ->
      restore_env(:salix_web, :composio_client_mod, prev_client)
      restore_env(:salix_web, :composio_settings_mod, prev_settings)
      restore_env(:comma_web, :expired_composio_fixture, prev_fixture)
    end)

    SystemsRuntime.put_env(:salix_web, :composio_client_mod, ExpiredComposioStub)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, ExpiredComposioStub)

    # 1. Owned EXPIRED Composio account surfaces :reauthorization_required -> class="reconnect"
    # even when Composio rejects proxy session creation.
    SystemsRuntime.put_env(:comma_web, :expired_composio_fixture, %{
      user_id: workspace["default_group_id"],
      toolkit: "gmail",
      status: "EXPIRED"
    })

    assert {:error, :reauthorization_required} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               user["id"],
               gmail_source,
               SystemsClock.utc_now()
             )

    assert {:ok, %{failures: [%{"class" => "reconnect", "appId" => "gmail"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(
               workspace,
               [gmail_source],
               member_user_id: user["id"]
             )

    # 2. Cross-group EXPIRED account still fails closed as identity, never leaking status.
    SystemsRuntime.put_env(:comma_web, :expired_composio_fixture, %{
      user_id: "grp_other_tenant",
      toolkit: "gmail",
      status: "EXPIRED"
    })

    assert {:error, :member_identity_or_source_unavailable} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               user["id"],
               gmail_source,
               SystemsClock.utc_now()
             )

    # 3. Scheduled Routine short-circuits with :insufficient_credits during ProactiveCheck
    # billing cooldown before collecting external sources.
    now = SystemsClock.utc_now()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -15 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, :insufficient_credits}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    {:ok, sched_run} =
      %Comma.Data.RecommendationRun{}
      |> Comma.Data.RecommendationRun.changeset(%{
        profile_id: profile.id,
        workspace_id: workspace["id"],
        user_id: user["id"],
        generation: 99,
        trigger: "schedule",
        status: "pending",
        relevance_mode: "member",
        source_revision: profile.source_revision
      })
      |> Comma.Repo.insert()

    assert {:error, :insufficient_credits} =
             CommaWeb.RecommendationRuntime.generate(sched_run.id)
  end

  test "second-stage card authoring populates briefs, suppresses non-decision items, and degrades cleanly on failure" do
    archive = SystemsRuntime.get_env(:salix_agent, :event_archive_mod)
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, DraftLLM)
    on_exit(fn -> restore_env(:salix_agent, :event_archive_mod, archive) end)

    {user, workspace, profile, token, _connection} = member_fixture!()

    saved =
      request(:patch, workspace, token, "/settings", %{
        "autoEnableNewSources" => profile.auto_enable_new_sources,
        "schedule" => %{
          "enabled" => profile.schedule_enabled,
          "hour" => profile.schedule_hour,
          "minute" => profile.schedule_minute,
          "timezone" => profile.timezone
        },
        "relevanceMode" => "member"
      })

    assert saved.status == 200

    member_response([
      %{
        "id" => "decide-1",
        "title" => "Ship v0.4 today or wait",
        "url" => "https://linear.app/team/issue/decide-1",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"},
        "description" => "Decide whether to ship v0.4 today or wait for the fix."
      },
      %{
        "id" => "fyi-1",
        "title" => "FYI release notes posted",
        "url" => "https://linear.app/team/issue/fyi-1",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"},
        "description" => "For your information only."
      }
    ])

    # 1. Suppress FYI item while keeping actionable decision item with server-stamped brief.
    DraftLLM.brief_mode(:suppress_fyi)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert length(DraftLLM.brief_requests()) == 1
    assert [card] = snapshot["cards"]
    assert [only_row] = card["items"]
    prompt_id = only_row["action"]["promptId"]
    assert snapshot["prompts"][prompt_id]["sourceUrl"] == "https://linear.app/team/issue/decide-1"
    assert is_map(snapshot["briefs"][prompt_id])
    assert snapshot["briefs"][prompt_id]["understanding"] =~ "Ship v0.4"
    assert snapshot["briefs"][prompt_id]["deliveryMode"] == "prepare"

    # Archive check: card-authoring call carries explicit agent_id, round_id, and tenant_id.
    assert Enum.any?(DraftLLM.archives(), fn fact ->
             fact.boundary == :llm_request and fact.round_id == first_run_id <> ":briefs" and
               fact.agent_id == workspace["router_agent_id"] and
               fact.tenant_id == workspace["salix_tenant_id"]
           end)

    # 2. Failure in card authoring falls back to PR1 cards without suppressing items.
    DraftLLM.brief_mode(:failed)
    second = request(:post, workspace, token, "/refresh")
    assert second.status == 202
    second_run_id = Jason.decode!(second.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => fallback_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert [fallback_card] = fallback_snapshot["cards"]
    assert length(fallback_card["items"]) == 2
    refute Map.has_key?(fallback_snapshot, "briefs")
  end

  test "card authoring checks live GitHub/Slack state inside run subject fences, keeps post-merge Slack follow-ups, and deterministically drops closed native GitHub work" do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-live-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_id = "github-live-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id)

    pre_merge_review_url =
      "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000"

    pre_merge_release_url =
      "https://acme.slack.com/archives/C1/p1796407680000200?thread_ts=1796407100.000000"

    github_pr_url = "https://github.com/acme/app/pull/44"
    now_iso = DateTime.to_iso8601(SystemsClock.utc_now())

    Req.Test.stub(__MODULE__, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE"
          })

        "/api/search.messages" ->
          query = conn.query_params["query"] || ""

          matches =
            if String.starts_with?(query, "<@UMEMBER>") do
              [
                %{
                  "text" =>
                    "<@UMEMBER> Check PR #42 screenshots before merge\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000100",
                  "user" => "UBOT",
                  "username" => "Agent",
                  "permalink" => pre_merge_review_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                },
                %{
                  "text" =>
                    "<@UMEMBER> Once PR #42 merges, decide whether to release today\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000200",
                  "user" => "UOTHER",
                  "username" => "Lin",
                  "permalink" => pre_merge_release_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "has_more" => true,
            "messages" => [
              %{"ts" => conn.query_params["ts"], "user" => "UOTHER", "text" => "Thread root"}
            ]
          })

        "/api/conversations.info" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "app"}})

        "/api/users.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user" => %{
              "id" => conn.query_params["user"],
              "name" => "lin",
              "real_name" => "Lin",
              "is_bot" => false
            }
          })

        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          items =
            if String.contains?(conn.query_params["q"] || "", "review-requested:") do
              [
                %{
                  "id" => 44,
                  "number" => 44,
                  "title" => "Fix stale review queue",
                  "state" => "open",
                  "html_url" => github_pr_url,
                  "updated_at" => now_iso,
                  "pull_request" => %{},
                  "body" => "Please review"
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"items" => items, "incomplete_results" => false})

        "/notifications" ->
          Req.Test.json(conn, [])

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/repos/acme/app/pulls/42" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/42",
            "title" => "Simplify devices UI",
            "state" => "closed",
            "merged" => true,
            "merged_at" => "2026-12-04T19:42:18Z",
            "closed_at" => "2026-12-04T19:42:18Z"
          })

        "/repos/acme/app/pulls/44" ->
          Req.Test.json(conn, %{
            "html_url" => github_pr_url,
            "title" => "Fix stale review queue",
            "state" => "closed",
            "merged" => true,
            "merged_at" => now_iso,
            "closed_at" => now_iso
          })

        other ->
          flunk("unexpected provider request: #{other}")
      end
    end)

    # 1. Native GitHub review request #44 is deterministically suppressed before Stage 2;
    #    both Slack mentions referencing #42 reach Stage 2 with live `linked` state (incl. `truncated: true`),
    #    where Stage 2 suppresses the pre-merge screenshot review while keeping the post-merge release decision.
    DraftLLM.brief_mode(:respect_linked)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert [card] = snapshot["cards"]
    assert [only_row] = card["items"]
    prompt_id = only_row["action"]["promptId"]
    assert snapshot["prompts"][prompt_id]["sourceUrl"] == pre_merge_release_url

    assert [{brief_messages, _tools, _opts}] = DraftLLM.brief_requests()
    brief_input = Jason.decode!(List.last(brief_messages).content)
    assert length(brief_input["items"]) == 2
    refute Enum.any?(brief_input["items"], &(&1["toolkit"] == "github"))

    assert Enum.all?(brief_input["items"], fn item ->
             is_binary(item["itemTime"]) and
               Enum.any?(item["linked"], fn entry ->
                 entry["kind"] == "github_pull_request" and entry["ref"] == "acme/app#42" and
                   entry["merged"] == true and not Map.has_key?(entry, "url")
               end) and
               Enum.any?(item["linked"], fn entry ->
                 entry["kind"] == "slack_thread" and entry["truncated"] == true
               end)
           end)

    # 2. When Stage 2 LLM fails, native closed GitHub PR #44 stays suppressed
    #    while both Slack items degrade cleanly to PR1 cards.
    DraftLLM.brief_mode(:failed)
    second = request(:post, workspace, token, "/refresh")
    assert second.status == 202
    second_run_id = Jason.decode!(second.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => fallback_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    fallback_urls =
      fallback_snapshot["prompts"]
      |> Map.values()
      |> Enum.map(& &1["sourceUrl"])
      |> MapSet.new()

    refute MapSet.member?(fallback_urls, github_pr_url)
    assert MapSet.member?(fallback_urls, pre_merge_release_url)
    refute Map.has_key?(fallback_snapshot, "briefs")
  end

  test "card authoring never reads live evidence from a GitHub source absent from run.member_subjects" do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-fence-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_id = "github-fence-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id)

    slack_url =
      "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000"

    github_pr_hits = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          matches =
            if String.starts_with?(conn.query_params["query"] || "", "<@UMEMBER>") do
              [
                %{
                  "text" =>
                    "<@UMEMBER> Check PR #42 screenshots before merge\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000100",
                  "user" => "UOTHER",
                  "username" => "Lin",
                  "permalink" => slack_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => conn.query_params["ts"], "user" => "UOTHER", "text" => "Thread root"}
            ]
          })

        "/api/conversations.info" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "app"}})

        "/api/users.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user" => %{
              "id" => conn.query_params["user"],
              "name" => "lin",
              "real_name" => "Lin",
              "is_bot" => false
            }
          })

        # GitHub collection fails -> GitHub is omitted from run.member_subjects.
        "/user" ->
          Plug.Conn.send_resp(conn, 500, "unavailable")

        "/repos/acme/app/pulls/42" ->
          :atomics.add(github_pr_hits, 1, 1)

          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/42",
            "title" => "Secret private PR title",
            "state" => "closed",
            "merged" => true
          })

        other ->
          flunk("unexpected provider request: #{other}")
      end
    end)

    DraftLLM.brief_mode(:normal)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})

    assert :atomics.get(github_pr_hits, 1) == 0

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert [_card] = snapshot["cards"]
    assert [{brief_messages, _tools, _opts}] = DraftLLM.brief_requests()
    brief_input = Jason.decode!(List.last(brief_messages).content)
    assert [brief_item] = brief_input["items"]
    refute Enum.any?(brief_item["linked"] || [], &(&1["kind"] == "github_pull_request"))
  end

  test "card authoring skips live GitHub reads when the same binding is rebound to another account before Stage 2" do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-rebind-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_a = "github-rebind-a-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_b = "github-rebind-b-#{SystemsRuntime.Proc.unique_integer([:positive])}"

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
      SalixStore.OAuth.put(github_conn_a, %{
        "connection_id" => github_conn_a,
        "provider" => "github",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "github-token-a",
        "scopes" => ["repo"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member-a"}}
      })

    :ok =
      SalixStore.OAuth.put(github_conn_b, %{
        "connection_id" => github_conn_b,
        "provider" => "github",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "github-token-b",
        "scopes" => ["repo"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => %{"user_id" => 99, "login" => "member-b"}}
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
        github_conn_a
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

    slack_url =
      "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000"

    account_b_hits = :atomics.new(1, signed: false)
    github_pr_hits = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer github-token-b"] do
        :atomics.add(account_b_hits, 1, 1)
      end

      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          matches =
            if String.starts_with?(conn.query_params["query"] || "", "<@UMEMBER>") do
              [
                %{
                  "text" =>
                    "<@UMEMBER> Check PR #42 screenshots before merge\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000100",
                  "user" => "UOTHER",
                  "username" => "Lin",
                  "permalink" => slack_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => conn.query_params["ts"], "user" => "UOTHER", "text" => "Thread root"}
            ]
          })

        "/api/conversations.info" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "app"}})

        "/api/users.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user" => %{
              "id" => conn.query_params["user"],
              "name" => "lin",
              "real_name" => "Lin",
              "is_bot" => false
            }
          })

        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member-a"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/notifications" ->
          Req.Test.json(conn, [])

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/repos/acme/app/pulls/42" ->
          :atomics.add(github_pr_hits, 1, 1)

          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/42",
            "title" => "Account B private PR title",
            "state" => "closed",
            "merged" => true
          })

        other ->
          flunk("unexpected provider request: #{other}")
      end
    end)

    DraftLLM.mode(:hold)
    DraftLLM.brief_mode(:normal)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]

    task =
      SystemsRuntime.Task.async(fn ->
        RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})
      end)

    # Collection already recorded Account A in run.member_subjects; now rebind
    # the exact same binding_id in place to Account B before Stage 2 runs.
    settle_receive({:model_waiting, model})

    {:ok, rebound_binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "github",
        "github",
        github_conn_b
      )

    assert rebound_binding["binding_id"] == github_binding["binding_id"]

    SystemsRuntime.Proc.send(model, :continue)
    assert :ok = settled_await(task)

    assert Comma.Repo.get!(Comma.Data.RecommendationRun, first_run_id).status == "superseded"
    assert :atomics.get(account_b_hits, 1) == 0
    assert :atomics.get(github_pr_hits, 1) == 0

    assert [{brief_messages, _tools, _opts}] = DraftLLM.brief_requests()
    brief_raw = List.last(brief_messages).content
    refute String.contains?(brief_raw, "Account B private PR title")
    brief_input = Jason.decode!(brief_raw)
    assert [brief_item] = brief_input["items"]
    refute Enum.any?(brief_item["linked"] || [], &(&1["kind"] == "github_pull_request"))
  end

  test "MemberSourceIngest.perform/1 backs off zero-source profiles to 24h and wake/2 pulls them forward" do
    {user, workspace, profile, _token} = generation_fixture!()
    group = workspace["default_group_id"]

    # First run with active sources -> normal 15m schedule.
    assert :ok =
             perform_job(CommaWeb.MemberSourceIngest, %{
               "group_id" => group,
               "user_id" => user["id"]
             })

    [active_job] =
      all_enqueued(
        worker: CommaWeb.MemberSourceIngest,
        args: %{"group_id" => group, "user_id" => user["id"]}
      )

    Comma.Repo.delete!(active_job)

    # Disabling all sources backs the next schedule off to 24h (~23h45m later than active 15m).
    {:ok, _profile} =
      profile
      |> Ecto.Changeset.change(sources: [], relevance_mode: "member")
      |> Comma.Repo.update()

    assert :ok =
             perform_job(CommaWeb.MemberSourceIngest, %{
               "group_id" => group,
               "user_id" => user["id"]
             })

    [scheduled] =
      all_enqueued(
        worker: CommaWeb.MemberSourceIngest,
        args: %{"group_id" => group, "user_id" => user["id"]}
      )

    assert scheduled.state == "scheduled"
    assert DateTime.diff(scheduled.scheduled_at, active_job.scheduled_at, :second) >= 23 * 3_600

    assert :ok = CommaWeb.MemberSourceIngest.wake(group, user["id"])

    woken = Comma.Repo.get!(Oban.Job, scheduled.id)
    assert woken.state == "available"
  end

  test "ProactiveCheck external resolution reconciles active automatic unlinked MailInteraction to handled" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    source = hd(profile.sources)
    source_id = source["connectionId"]
    group = workspace["default_group_id"]
    now = SystemsClock.utc_now()

    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)

    toolkit = source["toolkit"] || "gmail"

    present = fn item_key, extra ->
      url = "https://example.com/" <> item_key
      ref = CommaWeb.ProactiveRoutine.reference(source_id, url, nil, nil, nil, nil, toolkit)
      key = SalixIM.MailInteraction.key(source_id, ref["source_ref"])

      {:ok, _result} =
        SalixIM.ConversationServer.mail_interaction(
          ctx.group_id,
          home,
          user["id"],
          workspace["router_agent_id"],
          Map.merge(
            %{
              "action" => "present",
              "key" => key,
              "account_id" => source_id,
              "thread_id" => ref["source_ref"],
              "message_id" => "msg-" <> item_key,
              "subject" => "Resolved matter " <> item_key,
              "text" => "Resolved matter " <> item_key,
              "source_url" => url,
              "automatic" => true,
              "request_id" => "req:" <> item_key
            },
            extra
          )
        )

      key
    end

    auto_key = present.("item-auto-resolved", %{})
    manual_key = present.("item-manual-resolved", %{"automatic" => false})
    SystemsClock.advance(95_000)
    task_key = present.("item-task-resolved", %{})

    {:ok, _} =
      SalixIM.ConversationServer.mail_interaction(
        ctx.group_id,
        home,
        user["id"],
        workspace["router_agent_id"],
        %{
          "action" => "link_task",
          "key" => task_key,
          "generation" => 1,
          "task_id" => "conv_linked_task_1",
          "request_id" => "req:task-link"
        }
      )

    keys = ["item-auto-resolved", "item-manual-resolved", "item-task-resolved"]

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: source_id,
      toolkit: source["toolkit"] || "gmail",
      current_keys: keys,
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    for item_key <- keys do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: source_id,
        toolkit: source["toolkit"] || "gmail",
        item_key: item_key,
        title: "Thread " <> item_key,
        excerpt: "Update: this thread is already resolved.",
        url: "https://example.com/" <> item_key,
        facts: %{"sender" => "Milo"},
        context: %{"text" => "already resolved"},
        fingerprint: "fp-resolved-" <> item_key,
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })
    end

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

    entries = SalixIM.MailInteraction.entries(conversation)

    assert entries[auto_key]["state"] == "handled"
    assert entries[manual_key]["state"] == "active"
    assert entries[task_key]["state"] == "active"
  end

  test "verification codes direct-deliver when fresh, quiet when expired, fall back to Router for junk, and enqueue followup on mid-check arrivals" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-direct-code-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    assert {:ok, _envelope} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert {:ok, _ws, ctx, home} =
             CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])

    source_id = "ca_direct_code_mail"

    Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: [
        %{
          "appId" => "gmail",
          "appName" => "Gmail",
          "connectionId" => source_id,
          "enabled" => true,
          "kind" => "composio",
          "toolkit" => "gmail"
        }
      ]
    )
    |> Comma.Repo.update!()

    now = SystemsClock.utc_now()
    fresh_ts = DateTime.add(now, -60, :second) |> DateTime.to_iso8601()
    expired_ts = DateTime.add(now, -11 * 60, :second) |> DateTime.to_iso8601()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: source_id,
      toolkit: "gmail",
      current_keys: ["code-fresh", "code-expired", "code-junk"],
      attempted_at: now,
      collected_at: now,
      baseline_at: DateTime.add(now, -3600, :second)
    })

    insert_code = fn key, relationship, msg_ts, code_str ->
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: source_id,
        toolkit: "gmail",
        item_key: key,
        title: "Nexitally Login Verification Code",
        excerpt: "Your Nexitally verification code is #{code_str}.",
        url: "https://mail.google.com/mail/u/0/#inbox/" <> key,
        relationship: relationship,
        facts: %{"messageTimestamp" => msg_ts, "sender" => "noreply@nexitally.example"},
        provider_ids: %{"messageId" => key, "threadId" => key},
        context: %{"text" => "Your Nexitally verification code is #{code_str}."},
        fingerprint: "fp-" <> key,
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })
    end

    insert_code.("code-fresh", "awaiting_your_reply", fresh_ts, "4756CF")
    insert_code.("code-expired", "awaiting_your_reply", expired_ts, "999999")
    insert_code.("code-junk", "in_your_junk_folder", fresh_ts, "777777")

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)
    items = Comma.MemberSourceItems.pending(profile.id, 10)
    views = Map.new(items, &{&1.item_key, CommaWeb.ProactiveCheck.view(&1)})

    make_handoff = fn key, code_str ->
      view = views[key]

      item =
        view
        |> Map.put("urgency", "high")
        |> Map.put("role", "act")
        |> Map.put("decision", "interrupt")
        |> Map.put("reason", "Login verification code")
        |> Map.put("assessment", %{
          "role" => "act",
          "link" => "account",
          "cost" => "Cannot finish login without code",
          "due" => nil,
          "reversible" => true,
          "repeats" => false,
          "code" => true
        })

      {view,
       {:ok,
        {:handoff, item,
         "Your Nexitally login code is #{code_str}. If this was not you signing in, ignore it and check the account."}}}
    end

    screened = [
      make_handoff.("code-fresh", "4756CF"),
      make_handoff.("code-expired", "999999"),
      make_handoff.("code-junk", "777777")
    ]

    assert {:ok, :routed} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv,
               screened,
               SystemsClock.system_time(:millisecond)
             )

    # 1) Fresh code delivered directly into Home as a visible agent message + no_wake context note.
    {:ok, home_msgs} =
      SalixIM.Conversations.list_group_conversation_messages(ctx.group_id, home,
        tail: 20,
        limit: 20
      )

    assert Enum.any?(home_msgs, fn m ->
             m["actor_type"] == "agent" and
               Enum.any?(m["content"] || [], fn b ->
                 b["type"] == "text" and String.contains?(b["text"] || "", "4756CF")
               end)
           end)

    # 2) Expired code settled quietly without creating a visible Home message or Router wake.
    refute Enum.any?(home_msgs, fn m ->
             Enum.any?(m["content"] || [], fn b ->
               b["type"] == "text" and String.contains?(b["text"] || "", "999999")
             end)
           end)

    expired_row =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.item_key == "code-expired"
        )
      )

    assert expired_row.attention["outcome"] == "quiet"
    assert expired_row.attention["reason"] =~ "expired"

    # 3) Junk-folder code did NOT direct-deliver (no visible agent message containing 777777);
    # instead it went through standard Router handoff (waking agent_input without no_wake).
    refute Enum.any?(home_msgs, fn m ->
             m["actor_type"] == "agent" and
               Enum.any?(m["content"] || [], fn b ->
                 b["type"] == "text" and String.contains?(b["text"] || "", "777777")
               end)
           end)

    # 4) Both fresh direct_home and junk handoff recorded code pool entries in Home metadata.
    {:ok, conv_after} = SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

    code_entries =
      SalixIM.MailInteraction.entries(conv_after)
      |> Map.values()
      |> Enum.filter(&(&1["pool"] == "code"))

    assert length(code_entries) == 2

    # 5) Followup enqueue: insert an unscreened arrival and verify maybe_enqueue_followup queues one job.
    Comma.Repo.update_all(
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and s.source_id == ^source_id
      ),
      set: [current_keys: ["code-fresh", "code-expired", "code-junk", "code-midcheck"]]
    )

    insert_code.("code-midcheck", "awaiting_your_reply", fresh_ts, "123456")
    assert Comma.MemberSourceItems.unscreened_pending?(profile.id)
    assert :ok = CommaWeb.ProactiveCheck.maybe_enqueue_followup(profile.id)

    assert_enqueued(
      worker: CommaWeb.ProactiveCheck,
      args: %{"profile_id" => profile.id}
    )
  end

  test "HomeMail handled and Proactive.thread closure synchronize OpenThreads and MemberSourceItems due_at" do
    {user, workspace, profile, _token} = generation_fixture!()
    group = workspace["default_group_id"]
    source = hd(profile.sources)
    source_id = source["connectionId"]
    now = SystemsClock.utc_now()
    due_at_ms = DateTime.to_unix(DateTime.add(now, 10 * 86_400, :second), :millisecond)
    vanta_url = "https://mail.google.com/mail/u/0/#inbox/vanta-sync-1"
    thread_url = "https://mail.google.com/mail/u/0/#inbox/vanta-sync-2"

    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)

    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            source_id => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "items" => [
                %{
                  "item_key" => "vanta-sync-1",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => vanta_url,
                  "title" => "Vanta SOC 2 Task 1",
                  "excerpt" => "Complete by Dec 24",
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{}
                },
                %{
                  "item_key" => "vanta-sync-2",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => thread_url,
                  "title" => "Vanta SOC 2 Task 2",
                  "excerpt" => "Complete by Dec 24",
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{}
                }
              ]
            }
          }
        },
        [source_id],
        now
      )

    rows =
      Comma.MemberSourceItems.current(profile.id)
      |> Enum.flat_map(& &1.items)
      |> Map.new(&{&1.item_key, &1})

    for key <- ["vanta-sync-1", "vanta-sync-2"] do
      :ok =
        Comma.MemberSourceItems.settle([rows[key]], %{
          "outcome" => "quiet",
          "role" => "act",
          "due_at" => due_at_ms,
          "at" => DateTime.to_unix(now, :millisecond),
          "assessment" => %{"link" => "assigned", "due" => "2026-12-24T10:00:00Z"}
        })
    end

    {:ok, :ok} =
      Comma.OpenThreads.upsert_assigned(profile.id, %{
        source_id: source_id,
        toolkit: "gmail",
        thread_key: "gmail:vanta-sync-1",
        summary: "Complete Vanta SOC 2 Task 1",
        url: vanta_url,
        due_on: ~D[2026-12-24],
        evidence_at: now
      })

    {:ok, :ok} =
      Comma.OpenThreads.upsert_assigned(profile.id, %{
        source_id: source_id,
        toolkit: "gmail",
        thread_key: "gmail:vanta-sync-2",
        summary: "Complete Vanta SOC 2 Task 2",
        url: thread_url,
        due_on: ~D[2026-12-24],
        evidence_at: now
      })

    # 1) Closing in Home via HomeMail.action(handled) resolves the OpenThread and clears due_at.
    matter_key = SalixIM.MailInteraction.key(source_id, "vanta-sync-1")

    {:ok, presented} =
      SalixIM.ConversationServer.mail_interaction(group, home, user["id"], ctx.agent_id, %{
        "action" => "present",
        "automatic" => true,
        "key" => matter_key,
        "request_id" => "present-vanta-1",
        "text" => "Vanta SOC 2 Task 1",
        "subject" => "Vanta SOC 2 Task 1",
        "account_id" => source_id,
        "thread_id" => "vanta-sync-1",
        "message_id" => "m1",
        "source_url" => vanta_url
      })

    assert {:ok, _} =
             CommaWeb.HomeMail.action(user, %{}, group, %{
               "action" => "handled",
               "key" => matter_key,
               "generation" => presented["generation"],
               "request_id" => "handled-vanta-1"
             })

    threads_after_home = Comma.OpenThreads.list(profile.id) |> Map.new(&{&1.url, &1})
    assert threads_after_home[vanta_url].status == "resolved"

    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, rows["vanta-sync-1"].id).attention[
             "due_at"
           ] == nil

    # 2) Closing via proactive.thread(resolved) clears due_at on the matching MemberSourceItem.
    thread2 = threads_after_home[thread_url]

    assert {:ok, %{"status" => "resolved"}} =
             CommaWeb.Proactive.thread(%{"id" => thread2.id, "status" => "resolved"}, ctx)

    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, rows["vanta-sync-2"].id).attention[
             "due_at"
           ] == nil

    assert Comma.MemberSourceItems.active_obligations(profile.id, 12) == []
  end

  test "route_screened prioritizes reserve over nearer-due ordinary items and deferred items do not consume the 3-handoff batch cap" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(group, home)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
    now_dt = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now_dt, :millisecond)

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    f.collect.([
      direct.("910", "<@UCOMMALOCAL> ordinary review 1"),
      direct.("911", "<@UCOMMALOCAL> ordinary review 2"),
      direct.("912", "<@UCOMMALOCAL> ordinary review 3"),
      direct.("913", "<@UCOMMALOCAL> ordinary review 4"),
      direct.("914", "<@UCOMMALOCAL> critical password exposure alert")
    ])

    by_suffix =
      Comma.MemberSourceItems.pending(profile.id, 20)
      |> Enum.map(&CommaWeb.ProactiveCheck.view/1)
      |> Map.new(fn v ->
        suffix = v["url"] |> String.split("/p") |> List.last()
        {suffix, v}
      end)

    due_in_7d =
      now_dt |> DateTime.add(7, :day) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    ordinary_screened =
      for {suffix, idx} <- [{"910", 1}, {"911", 2}, {"912", 3}, {"913", 4}] do
        item = by_suffix[suffix]

        judged =
          Map.merge(item, %{
            "decision" => "interrupt",
            "role" => "act",
            "urgency" => "high",
            "reason" => "Review due next week",
            "assessment" => %{
              "role" => "act",
              "link" => "named",
              "cost" => "Review slips",
              "due" => due_in_7d,
              "reversible" => true
            }
          })

        {item, {:ok, {:handoff, judged, "Please review item #{idx}."}}}
      end

    reserve_item = by_suffix["914"]

    reserve_judged =
      Map.merge(reserve_item, %{
        "decision" => "interrupt",
        "role" => "act",
        "urgency" => "critical",
        "reason" => "Exposed credentials need immediate rotation",
        "assessment" => %{
          "role" => "act",
          "link" => "account",
          "cost" => "Exposed credentials allow unauthorized account access",
          "due" => nil,
          "reversible" => false
        }
      })

    screened =
      ordinary_screened ++
        [{reserve_item, {:ok, {:handoff, reserve_judged, "Rotate exposed password now."}}}]

    inputs_before = length(f.router_inputs.())

    assert {:ok, :routed} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv,
               screened,
               now_ms
             )

    new_inputs = Enum.drop(f.router_inputs.(), inputs_before)
    assert length(new_inputs) == 3

    # Undated irreversible reserve routes FIRST ahead of nearer-due ordinary items,
    # and the next two ordinary items route in order up to the 3-handoff batch cap
    # without spacing delays; the remaining two stay pending for follow-up.
    [first_input, second_input, third_input] =
      Enum.map(new_inputs, fn %{"agent_input" => %{content: content}} -> content end)

    assert first_input =~ "p914"
    assert first_input =~ ~s("pool":"reserve")
    assert second_input =~ "p910"
    assert second_input =~ ~s("pool":"ordinary")
    assert third_input =~ "p911"
    assert third_input =~ ~s("pool":"ordinary")

    for suffix <- ~w(912 913) do
      row =
        Comma.Repo.one!(
          from(i in Comma.Data.MemberSourceItem,
            where: i.profile_id == ^profile.id and like(i.url, ^"%p#{suffix}")
          )
        )

      assert is_nil(row.attention)
    end
  end

  test "route_screened isolates single-item :mail_operation_pending conflicts, honors handoff_limit, and keeps pending present out of routed_earlier" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
    now_dt = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now_dt, :millisecond)

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    f.collect.([
      direct.("920", "<@UCOMMALOCAL> critical alert A"),
      direct.("921", "<@UCOMMALOCAL> critical alert B"),
      direct.("922", "<@UCOMMALOCAL> critical alert C")
    ])

    by_suffix =
      Comma.MemberSourceItems.pending(profile.id, 20)
      |> Enum.map(&CommaWeb.ProactiveCheck.view/1)
      |> Map.new(fn v ->
        suffix = v["url"] |> String.split("/p") |> List.last()
        {suffix, v}
      end)

    # Seed an in-flight `pending` mail_interaction on item 920 so routing 920 hits :mail_operation_pending.
    item_920 = by_suffix["920"]

    ref_920 =
      CommaWeb.ProactiveRoutine.reference(
        item_920["sourceId"],
        item_920["url"],
        item_920["promptContext"],
        item_920["threadId"],
        item_920["messageId"],
        item_920["sourceVersion"],
        item_920["toolkit"]
      )

    source_ref_920 = ref_920["source_ref"]
    obs_920 = ref_920["observation_id"]
    key_920 = SalixIM.MailInteraction.key(item_920["sourceId"], source_ref_920)

    {:ok, conv0} = SalixIM.Conversations.get_group_conversation_record(group, home)
    meta0 = conv0["metadata"] || %{}
    existing = Map.get(meta0, "mail_interactions") || %{}

    pending_entry = %{
      "owner_id" => f.user["id"],
      "key" => key_920,
      "account_id" => item_920["sourceId"],
      "source_ref" => source_ref_920,
      "message_id" => obs_920,
      "generation" => 1,
      "state" => "presented",
      "pending" => %{"command" => %{"action" => "present", "request_id" => "other-req"}}
    }

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation_metadata_key(
               group,
               home,
               "mail_interactions",
               Map.put(existing, key_920, pending_entry)
             )

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(group, home)

    # A pending present entry must NOT be treated as already routed.
    routed_pending = SalixIM.MailInteraction.entries(conv)
    refute CommaWeb.ProactiveCheck.already_routed?(routed_pending, MapSet.new(), item_920)

    routed_completed = %{key_920 => Map.put(pending_entry, "pending", nil)}
    assert CommaWeb.ProactiveCheck.already_routed?(routed_completed, MapSet.new(), item_920)

    make_reserve = fn suffix, msg ->
      item = by_suffix[suffix]

      judged =
        Map.merge(item, %{
          "decision" => "interrupt",
          "role" => "act",
          "urgency" => "critical",
          "reason" => "Security incident #{suffix}",
          "assessment" => %{
            "role" => "act",
            "link" => "account",
            "cost" => "Irreversible compromise",
            "due" => nil,
            "reversible" => false
          }
        })

      {item, {:ok, {:handoff, judged, msg}}}
    end

    screened = [
      make_reserve.("920", "Alert 920"),
      make_reserve.("921", "Alert 921"),
      make_reserve.("922", "Alert 922")
    ]

    inputs_before = length(f.router_inputs.())

    # handoff_limit = 1: item 920 fails with :mail_operation_pending without blocking sibling 921;
    # sibling 921 routes (consuming the 1 slot), and 922 waits for follow-up.
    assert {:error, :mail_operation_pending} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv,
               screened,
               now_ms,
               1
             )

    new_inputs = Enum.drop(f.router_inputs.(), inputs_before)
    assert length(new_inputs) == 1
    assert hd(new_inputs)["agent_input"][:content] =~ "p921"

    row_920 =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and like(i.url, "%p920")
        )
      )

    row_921 =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and like(i.url, "%p921")
        )
      )

    row_922 =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and like(i.url, "%p922")
        )
      )

    assert is_nil(row_920.attention)
    assert row_921.attention["outcome"] == "routed"
    assert is_nil(row_922.attention)

    # Clear 922 so only 920 remains, then verify consume does NOT mark pending 920 as routed_earlier.
    :ok =
      Comma.MemberSourceItems.settle([row_922], %{
        "outcome" => "deferred",
        "reason" => "quiet_hours",
        "pool" => "ordinary",
        "at" => now_ms - 60_000,
        "next_at" => now_ms - 1_000
      })

    assert Comma.MemberSourceItems.ready_followup_pending?(profile.id)

    # Verify maybe_enqueue_followup queues a job for due deferred items (not just unscreened).
    :ok = Comma.MemberSourceItems.settle([row_920], %{"outcome" => "quiet", "at" => now_ms})
    refute Comma.MemberSourceItems.unscreened_pending?(profile.id)
    assert Comma.MemberSourceItems.ready_followup_pending?(profile.id)
    assert :ok = CommaWeb.ProactiveCheck.maybe_enqueue_followup(profile.id)
  end

  test "ProactiveResearch runtime slack_search runs bounded member search with auth fencing, cached names, and graceful degradation" do
    {user, workspace, profile, _token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-research-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_id = "github-research-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)
    slack_source = Enum.find(profile.sources, &(&1["appId"] == "slack"))

    # Warm cached display name so runtime formatting resolves U09HEYANG without extra HTTP calls.
    assert "heyang" ==
             CommaWeb.SlackLocalMirror.user_name("TWORKSPACE", "U09HEYANG", fn -> "heyang" end)

    candidate_url = "https://acme.slack.com/archives/C0ALERTS/p1797210300000100"

    Req.Test.stub(__MODULE__, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")
      conn = Plug.Conn.fetch_query_params(conn)

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE"
          })

        "/api/search.messages" ->
          assert conn.query_params["sort"] == "timestamp"
          assert conn.query_params["sort_dir"] == "desc"
          assert conn.query_params["highlight"] == "false"

          case conn.query_params["query"] do
            "in:#comma-app-alerts DeepSeek" ->
              Req.Test.json(conn, %{
                "ok" => true,
                "messages" => %{
                  "matches" => [
                    %{
                      "text" => "Candidate itself",
                      "ts" => "1797210300.000100",
                      "username" => "cue_alerts",
                      "permalink" => candidate_url <> "?thread_ts=1797210300.000100",
                      "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"}
                    },
                    %{
                      "text" => "",
                      "ts" => "1797210400.000200",
                      "user" => "U09HEYANG",
                      "permalink" => "https://acme.slack.com/archives/C0ALERTS/p1797210400000200",
                      "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"},
                      "attachments" => [
                        %{"title" => "Alert open: DeepSeek 994.8 CNY", "text" => "Still firing"}
                      ],
                      "next" => %{"user" => "U09HEYANG", "text" => "checking key"}
                    }
                  ]
                }
              })

            "trigger_missing_scope" ->
              Req.Test.json(conn, %{"ok" => false, "error" => "missing_scope"})
          end
      end
    end)

    ctx = %{group_id: workspace["default_group_id"]}
    env = CommaWeb.ProactiveResearch.from_runtime(workspace, ctx, profile, candidate_url)

    [%{"source" => "slack_search", "matches" => [match]}] =
      CommaWeb.ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "in:#comma-app-alerts DeepSeek"}],
        env
      )

    assert match["channel"] == "#comma-app-alerts"
    assert match["author"] == "heyang"
    assert match["text"] =~ "Alert open: DeepSeek 994.8 CNY"
    assert match["context"] == ["[next] heyang: checking key"]

    # Slack method errors degrade cleanly to empty matches without crashing screening.
    assert {:error, {:member_provider_error, "missing_scope"}} =
             CommaWeb.RecommendationOAuthSource.slack_search(
               workspace,
               user["id"],
               slack_source,
               "trigger_missing_scope"
             )

    [%{"source" => "slack_search", "matches" => []}] =
      CommaWeb.ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "trigger_missing_scope"}],
        env
      )

    # Identity mismatch (wrong user_id, same user + wrong team_id, or bot token) fails closed.
    for {label, auth_payload} <- [
          {"wrong_user", %{"ok" => true, "user_id" => "UOTHER", "team_id" => "TWORKSPACE"}},
          {"wrong_team", %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TOTHER"}},
          {"bot_token",
           %{
             "ok" => true,
             "user_id" => "UMEMBER",
             "team_id" => "TWORKSPACE",
             "bot_id" => "B01BOT"
           }}
        ] do
      CommaWeb.SlackLocalMirror.clear_cache()

      Req.Test.stub(__MODULE__, fn conn ->
        path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

        case path do
          "/api/auth.test" ->
            Req.Test.json(conn, auth_payload)

          _ ->
            flunk("search.messages must not be called on #{label}")
        end
      end)

      assert {:error, :member_source_identity_mismatch} =
               CommaWeb.RecommendationOAuthSource.slack_search(
                 workspace,
                 user["id"],
                 slack_source,
                 "DeepSeek"
               )

      [%{"source" => "slack_search", "matches" => []}] =
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
    end

    # Rate-limited search.messages (HTTP 429) makes exactly ONE HTTP call (no outer retry)
    # and degrades cleanly to empty matches.
    CommaWeb.SlackLocalMirror.clear_cache()
    search_calls = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE"
          })

        "/api/search.messages" ->
          :atomics.add(search_calls, 1, 1)

          conn
          |> Plug.Conn.put_status(429)
          |> Req.Test.json(%{"ok" => false, "error" => "ratelimited"})
      end
    end)

    [%{"source" => "slack_search", "matches" => []}] =
      CommaWeb.ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "DeepSeek"}],
        env
      )

    assert :atomics.get(search_calls, 1) == 1

    # Result cap: Slack returning 5 matches is capped to 3 formatted matches.
    CommaWeb.SlackLocalMirror.clear_cache()

    Req.Test.stub(__MODULE__, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          matches =
            for idx <- 1..5 do
              %{
                "text" => "Match #{idx}",
                "ts" => "1797210#{400 + idx}.000100",
                "username" => "ops",
                "permalink" =>
                  "https://acme.slack.com/archives/C0ALERTS/p1797210#{400 + idx}000100",
                "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"}
              }
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})
      end
    end)

    {[%{"source" => "slack_search", "matches" => capped}], ok_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert length(capped) == 3

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=ok raw_matches=5 kept_matches=3 duration_ms=\d+/,
             ok_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, ok_log)) == 1

    refute ok_log =~ "DeepSeek"
    refute ok_log =~ "Match 1"
    refute ok_log =~ "comma-app-alerts"
    refute ok_log =~ "C0ALERTS"

    # Missing `enabled: true` is NOT admitted when building the research environment.
    missing_enabled_sources =
      Enum.map(profile.sources, fn s ->
        if s["appId"] == "slack", do: Map.delete(s, "enabled"), else: s
      end)

    profile_missing_enabled = %{profile | sources: missing_enabled_sources}

    Req.Test.stub(__MODULE__, fn _conn ->
      flunk("slack_search must not run when enabled is not explicitly true")
    end)

    env_missing_enabled =
      CommaWeb.ProactiveResearch.from_runtime(
        workspace,
        ctx,
        profile_missing_enabled,
        candidate_url
      )

    {[%{"source" => "slack_search", "matches" => []}], no_grant_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env_missing_enabled
        )
      end)

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=no_grant duration_ms=\d+/,
             no_grant_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, no_grant_log)) == 1
    refute no_grant_log =~ "DeepSeek"

    # Runtime exceptions (including Repo/closure raises), throws, and hard task kills on timeout
    # each emit exactly one anonymized info log from the parent process; replay emits none.
    {[%{"source" => "slack_search", "matches" => []}], exc_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "SecretQuery"}],
          Map.put(env, :slack_search, fn _ -> raise "boom SecretQuery" end)
        )
      end)

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=exception duration_ms=\d+/,
             exc_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, exc_log)) == 1
    refute exc_log =~ "SecretQuery"
    refute exc_log =~ "boom"

    {[%{"source" => "slack_search", "matches" => []}], timeout_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "SlowSecret"}],
          Map.put(env, :slack_search, fn _ ->
            receive do
              :never -> :ok
            end
          end),
          timeout_ms: 0
        )
      end)

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=timeout duration_ms=\d+/,
             timeout_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, timeout_log)) == 1
    refute timeout_log =~ "SlowSecret"

    replay_env =
      CommaWeb.ProactiveResearch.from_replay(%{}, nil, slack_search: fn _ -> [] end)

    {[%{"source" => "slack_search", "matches" => []}], replay_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "ReplayQuery"}],
          replay_env
        )
      end)

    assert Regex.scan(~r/proactive_research_slack_search /, replay_log) == []

    # Disabling Slack source in DB (while keeping OAuth active) mid-check blocks subsequent
    # searches on an already-constructed `env` without making any Slack HTTP call.
    enabled_sources = profile.sources

    disabled_sources =
      Enum.map(enabled_sources, fn s ->
        if s["appId"] == "slack", do: Map.put(s, "enabled", false), else: s
      end)

    profile =
      Comma.Repo.update!(
        Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: disabled_sources)
      )

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             false

    pre_disable_calls = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      :atomics.add(pre_disable_calls, 1, 1)
      Req.Test.json(conn, %{"ok" => true})
    end)

    {[%{"source" => "slack_search", "matches" => []}], disabled_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert disabled_log =~ "proactive_research_slack_search outcome=source_disabled duration_ms="
    refute disabled_log =~ "DeepSeek"

    assert :atomics.get(pre_disable_calls, 1) == 0

    # Re-enable Slack from the persisted DB struct, verify DB enabled == true, then disable
    # mid-flight (inside search.messages) and assert search ran once, DB is disabled, and
    # the post-call check abandoned the returned result.
    profile =
      Comma.Repo.update!(
        Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: enabled_sources)
      )

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             true

    CommaWeb.SlackLocalMirror.clear_cache()
    mid_flight_search_calls = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          :atomics.add(mid_flight_search_calls, 1, 1)

          _ =
            Comma.Repo.update!(
              Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: disabled_sources)
            )

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Should be abandoned after mid-flight disable",
                  "ts" => "1797210900.000100",
                  "username" => "ops",
                  "permalink" => "https://acme.slack.com/archives/C0ALERTS/p1797210900000100",
                  "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"}
                }
              ]
            }
          })
      end
    end)

    {[%{"source" => "slack_search", "matches" => []}], mid_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert mid_log =~ "proactive_research_slack_search outcome=revoked_mid_request duration_ms="
    refute mid_log =~ "DeepSeek"

    assert :atomics.get(mid_flight_search_calls, 1) == 1

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             false

    # Re-enable Slack from persisted DB struct, then rebind the SAME binding_id to a different
    # Slack team: assert the binding now resolves to TOTHERTEAM, old pinned `env` makes 0 HTTP
    # calls and returns [], while a fresh `env_rebound` succeeds against TOTHERTEAM.
    profile =
      Comma.Repo.update!(
        Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: enabled_sources)
      )

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             true

    other_conn_id = "slack-rebound-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(other_conn_id, %{
        "connection_id" => other_conn_id,
        "provider" => "slack",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "slack-token-other-team",
        "scopes" => ["search:read", "channels:history", "chat:write"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{
          "metadata" => %{"authed_user_id" => "UMEMBER", "team_id" => "TOTHERTEAM"}
        }
      })

    {:ok, _, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "slack",
        "slack",
        other_conn_id
      )

    assert {:ok, %{"provider_workspace_id" => "TOTHERTEAM", "connection_id" => ^other_conn_id}} =
             CommaWeb.RecommendationMemberIdentity.resolve(workspace, user["id"], slack_source)

    CommaWeb.SlackLocalMirror.clear_cache()
    rebind_http_calls = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      :atomics.add(rebind_http_calls, 1, 1)
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TOTHERTEAM"})

        "/api/search.messages" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Fresh search after rebind",
                  "ts" => "1797210950.000100",
                  "username" => "ops",
                  "permalink" => "https://other.slack.com/archives/C0NEWTEAM/p1797210950000100",
                  "channel" => %{"id" => "C0NEWTEAM", "name" => "ops"}
                }
              ]
            }
          })
      end
    end)

    {[%{"source" => "slack_search", "matches" => []}], rebind_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert rebind_log =~ "proactive_research_slack_search outcome=search_error duration_ms="
    refute rebind_log =~ "DeepSeek"

    assert :atomics.get(rebind_http_calls, 1) == 0

    env_rebound =
      CommaWeb.ProactiveResearch.from_runtime(workspace, ctx, profile, candidate_url)

    assert [%{"source" => "slack_search", "matches" => [rebound_match]}] =
             CommaWeb.ProactiveResearch.run(
               [%{"source" => "slack_search", "query" => "DeepSeek"}],
               env_rebound
             )

    assert rebound_match["text"] == "Fresh search after rebind"
    assert :atomics.get(rebind_http_calls, 1) == 2
  end

  test "legacy budget-deferred rows with rechecks=4 and no due_at wake at next_at, survive night re-deferral, and deliver once while withdrawn mail stays silent" do
    f = withdrawal_fixture!()
    pid = profile_id(f)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, pid)
    hour = 60 * 60 * 1000

    # Put owner in Asia/Shanghai, register the Gmail test source on profile, and advance to 23:00 local (quiet hours).
    Comma.Repo.update!(
      Ecto.Changeset.change(profile,
        timezone: "Asia/Shanghai",
        sources:
          (profile.sources || []) ++
            [%{"connectionId" => "ca-mail-legacy", "toolkit" => "gmail", "enabled" => true}]
      )
    )

    now = SystemsClock.utc_now()
    shanghai_hour = rem(now.hour + 8, 24)
    advance_hours = if shanghai_hour >= 22 or shanghai_hour < 8, do: 0, else: 23 - shanghai_hour
    if advance_hours > 0, do: SystemsClock.advance(advance_hours * hour)

    due = SystemsClock.utc_now() |> DateTime.add(25, :hour) |> DateTime.truncate(:second)

    reasons = [
      {"801", "notification_budget"},
      {"802", "handoff_budget"},
      {"803", "budgets"},
      {"804", "screen_cap"}
    ]

    f.collect.(
      Enum.map(reasons, fn {ts, _reason} ->
        f.approval.(ts)
        |> Map.put(
          "text",
          "<@UCOMMALOCAL> can you approve launch #{ts} by #{DateTime.to_iso8601(due)}?"
        )
      end)
    )

    # Also seed a non-truncated Gmail item, mark it legacy budget-deferred (rechecks=4, no due_at),
    # then withdraw it via a clean empty inbox collection (e.g. answered/archived mail).
    t_mail = SystemsClock.utc_now()

    {:ok, _} =
      Comma.MemberSourceItems.record(
        pid,
        %{
          collected: %{
            "ca-mail-legacy" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          },
          failed: %{}
        },
        [f.account, "ca-mail-legacy"],
        t_mail
      )

    {:ok, _} =
      Comma.MemberSourceItems.record(
        pid,
        %{
          collected: %{
            "ca-mail-legacy" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => [
                %{
                  "item_key" => "legacy-withdrawn-1",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => "https://mail.google.com/mail/u/0/#inbox/legacy-withdrawn-1",
                  "title" => "Withdrawn legacy mail",
                  "excerpt" => "Please confirm invoice",
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{"threadId" => "legacy-withdrawn-1", "messageId" => "m-w1"}
                }
              ]
            }
          },
          failed: %{}
        },
        [f.account, "ca-mail-legacy"],
        DateTime.add(t_mail, 1, :second)
      )

    now_ms = SystemsClock.system_time(:millisecond)
    due_next = now_ms + 60_000

    for {ts, reason} <- reasons do
      row =
        Comma.Repo.one!(
          from(i in Comma.Data.MemberSourceItem,
            where: i.profile_id == ^pid and like(i.url, ^"%p#{ts}")
          )
        )

      :ok =
        Comma.MemberSourceItems.settle([row], %{
          "outcome" => "deferred",
          "reason" => reason,
          "pool" => "ordinary",
          "at" => now_ms - 30_000,
          "next_at" => due_next,
          "rechecks" => 4
        })
    end

    mail_row =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^pid and i.source_id == "ca-mail-legacy"
        )
      )

    :ok =
      Comma.MemberSourceItems.settle([mail_row], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "at" => now_ms - 30_000,
        "next_at" => due_next,
        "rechecks" => 4
      })

    # Withdraw the Gmail item in a non-truncated collection.
    {:ok, _} =
      Comma.MemberSourceItems.record(
        pid,
        %{
          collected: %{
            "ca-mail-legacy" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          },
          failed: %{}
        },
        [f.account, "ca-mail-legacy"],
        DateTime.add(t_mail, 2, :second)
      )

    # Before next_at: wakeup scheduler sees the legacy rechecks=4 rows.
    assert Comma.MemberSourceItems.next_wakeup_at(pid) == due_next
    refute Comma.MemberSourceItems.pending?(pid)

    # At next_at (still 23:01 Asia/Shanghai): only the 4 active Slack rows wake (not withdrawn mail),
    # and ProactiveCheck re-defers them for quiet_hours without carrying legacy rechecks=4.
    SystemsClock.advance(60_000)
    pending_urls = f.pending.()
    assert length(pending_urls) == 4
    refute Enum.any?(pending_urls, &String.contains?(&1, "legacy-withdrawn-1"))

    assert :ok = f.check.()
    assert f.router_inputs.() == []

    morning_times =
      for {ts, _reason} <- reasons do
        row =
          Comma.Repo.one!(
            from(i in Comma.Data.MemberSourceItem,
              where: i.profile_id == ^pid and like(i.url, ^"%p#{ts}")
            )
          )

        assert %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => morning_at} =
                 row.attention

        refute Map.has_key?(row.attention, "rechecks")
        morning_at
      end

    morning_at = Enum.min(morning_times)
    assert Comma.MemberSourceItems.next_wakeup_at(pid) == morning_at

    # At 09:00 Asia/Shanghai: all 4 wake and deliver once each across 3 + 1 passes; withdrawn mail never delivers.
    SystemsClock.advance(morning_at - SystemsClock.system_time(:millisecond))
    assert :ok = f.check.()
    assert length(f.router_inputs.()) == 3
    assert Comma.MemberSourceItems.ready_followup_pending?(pid)

    assert :ok = f.check.()
    assert length(f.router_inputs.()) == 4
    refute Comma.MemberSourceItems.pending?(pid)

    # Another check delivers nothing extra.
    assert :ok = f.check.()
    assert length(f.router_inputs.()) == 4

    for {ts, _reason} <- reasons do
      row =
        Comma.Repo.one!(
          from(i in Comma.Data.MemberSourceItem,
            where: i.profile_id == ^pid and like(i.url, ^"%p#{ts}")
          )
        )

      assert row.attention["outcome"] == "routed"
    end

    reloaded_mail = Comma.Repo.get!(Comma.Data.MemberSourceItem, mail_row.id)
    assert reloaded_mail.attention["outcome"] == "deferred"
    refute Enum.any?(f.router_inputs.(), &String.contains?(inspect(&1), "legacy-withdrawn-1"))
  end

  test "real pooled Outlook collection splits calendar events into data.items, reserves reply slots, hides dismissed moved URLs, and omits answeredThreads from bound metrics" do
    f = withdrawal_fixture!()
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])
    now = SystemsClock.utc_now()
    t0 = DateTime.add(now, -600, :second)
    t1 = DateTime.add(now, -300, :second)

    profile =
      profile
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "ca-out-pool",
            "appId" => "outlook",
            "appName" => "Outlook",
            "enabled" => true,
            "memberSubject" => %{"provider_user_id" => "ou-1"}
          }
        ]
      )
      |> Comma.Repo.update!()

    make_mail = fn key, rel, title ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "url" => "https://outlook.office.com/mail/#{key}",
        "title" => title,
        "excerpt" => title,
        "context" => %{"text" => title},
        "relationship" => rel,
        "facts" => %{"messageTimestamp" => "2026-12-15T09:00:00Z", "sender" => "a@x.test"},
        "provider_ids" => %{"messageId" => key, "threadId" => "th-#{key}"}
      }
    end

    rec = fn items, at, answered ->
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-out-pool" => %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "subject" => %{"provider_user_id" => "ou-1"},
              "bound" => %{"truncated" => false, "kept" => length(items), "dropped" => 0},
              "items" => items,
              "answered_threads" => answered,
              "collected_at" => DateTime.to_unix(at, :millisecond)
            }
          }
        },
        ["ca-out-pool"],
        at
      )
    end

    assert {:ok, _} = rec.([], t0, %{})
    orig_dismissed = make_mail.("dis-1", "your_recent_inbox_and_upcoming_events", "Dismiss me")
    assert {:ok, %{new: 1}} = rec.([orig_dismissed], t1, %{})

    assert {:ok, _} =
             Recommendations.dismiss(
               f.user,
               %{},
               f.workspace["id"],
               "ca-out-pool",
               orig_dismissed["url"]
             )

    moved_dismissed = %{
      orig_dismissed
      | "item_key" => "dis-2",
        "url" => "https://outlook.office.com/mail/dis-2",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "dis-2", "threadId" => "th-dis-1"}
    }

    inbox_39 =
      for n <- 1..39,
          do: make_mail.("in-#{n}", "your_recent_inbox_and_upcoming_events", "Inbox #{n}")

    reply = make_mail.("rep-1", "replied_in_your_thread", "Reply in thread")

    event = %{
      "item_key" => "ev-1",
      "toolkit" => "outlook",
      "url" => "https://outlook.office.com/calendar/ev-1",
      "title" => "Design sync",
      "excerpt" => "Sync",
      "context" => %{"text" => "Sync"},
      "relationship" => "your_recent_inbox_and_upcoming_events",
      "facts" => %{"kind" => "event"},
      "provider_ids" => %{"eventId" => "ev-1"}
    }

    assert {:ok, _} =
             rec.(
               [moved_dismissed] ++ inbox_39 ++ [reply, event],
               now,
               %{"th-closed" => DateTime.to_unix(now, :microsecond)}
             )

    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    assert {:ok, collection} =
             CommaWeb.MemberSourceIngest.collection(f.workspace, profile, max_age_s: 900)

    [raw_fact] = collection.facts
    assert length(raw_fact["data"]["messages"]) == 41
    assert [%{"id" => "ev-1"}] = raw_fact["data"]["items"]
    refute Map.has_key?(raw_fact["bound"], "answeredThreads")
    assert raw_fact["priorUrls"][moved_dismissed["url"]] == [orig_dismissed["url"]]

    kept =
      collection
      |> CommaWeb.RecommendationMailTasks.prepare(f.workspace)
      |> CommaWeb.MemberSourceIngest.keep_mail()

    [fact] = kept.facts
    assert length(fact["data"]["messages"]) == 40
    kept_urls = MapSet.new(fact["items"], & &1["url"])
    assert MapSet.member?(kept_urls, event["url"])
    assert MapSet.member?(kept_urls, reply["url"])
    assert MapSet.size(kept_urls) == 41

    evidence = Recommendations.source_evidence(kept.facts)
    assert moved_dismissed["url"] in evidence["ca-out-pool"]
    refute orig_dismissed["url"] in evidence["ca-out-pool"]
    filtered = CommaWeb.RecommendationRuntime.undismissed(profile, evidence, kept.facts)
    refute moved_dismissed["url"] in filtered["ca-out-pool"]
    assert reply["url"] in filtered["ca-out-pool"]

    # MemberSourceItems.find resolves the relocated item via its old URL within the same source.
    assert %{item_key: "dis-2"} =
             Comma.MemberSourceItems.find(
               f.workspace["id"],
               f.user["id"],
               "ca-out-pool",
               orig_dismissed["url"]
             )

    # ProactiveCheck shares the same source-scoped alias dismissal rule (zero screening/delivery
    # for the moved dismissed item, while a truly newer reply in the same thread still enters),
    # and auto-resolved closes pre-move assigned OpenThreads via source-scoped aliases only.
    new_in_thread = %{
      make_mail.(
        "dis-new",
        "your_recent_inbox_and_upcoming_events",
        "New follow-up in thread — please review"
      )
      | "facts" => %{"messageTimestamp" => "2026-12-15T11:00:00Z", "sender" => "a@x.test"},
        "provider_ids" => %{"messageId" => "dis-new", "threadId" => "th-dis-1"}
    }

    res_orig = %{
      make_mail.(
        "res-1",
        "your_recent_inbox_and_upcoming_events",
        "Launch checklist — already resolved"
      )
      | "facts" => %{"messageTimestamp" => "2026-12-15T09:30:00Z", "sender" => "res@x.test"}
    }

    res_moved = %{
      res_orig
      | "item_key" => "res-2",
        "url" => "https://outlook.office.com/mail/res-2",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "res-2", "threadId" => "th-res-1"}
    }

    t_res = DateTime.add(now, 30, :second)
    assert {:ok, _} = rec.([moved_dismissed, res_orig], t_res, %{})

    t_check = DateTime.add(now, 60, :second)
    assert {:ok, _} = rec.([moved_dismissed, new_in_thread, res_moved], t_check, %{})

    profile
    |> Ecto.Changeset.change(
      sources:
        profile.sources ++
          [
            %{
              "connectionId" => "ca-out-pool-2",
              "appId" => "outlook",
              "appName" => "Outlook",
              "enabled" => true,
              "memberSubject" => %{"provider_user_id" => "ou-2"}
            }
          ]
    )
    |> Comma.Repo.update!()

    assert {:ok, _} =
             Comma.MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "ca-out-pool-2" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "items" => [],
                     "bound" => %{"truncated" => false},
                     "collected_at" => DateTime.to_unix(t0, :millisecond)
                   }
                 }
               },
               ["ca-out-pool", "ca-out-pool-2"],
               t0
             )

    for sid <- ["ca-out-pool", "ca-out-pool-2"] do
      {:ok, :ok} =
        Comma.OpenThreads.upsert_assigned(profile.id, %{
          source_id: sid,
          toolkit: "outlook",
          thread_key: "outlook:th-res-1",
          summary: "Launch checklist",
          url: res_orig["url"],
          due_on: ~D[2026-12-24],
          evidence_at: now
        })
    end

    assert :ok = f.check.()

    screened_titles =
      DraftLLM.requests()
      |> Enum.flat_map(fn {messages, _tools, _opts} ->
        case List.last(messages) do
          %{role: "user", content: body} when is_binary(body) ->
            case Jason.decode(body) do
              {:ok, %{"candidates" => candidates}} when is_list(candidates) ->
                Enum.map(candidates, & &1["title"])

              _ ->
                []
            end

          _ ->
            []
        end
      end)

    assert Enum.sort(screened_titles) ==
             Enum.sort([new_in_thread["title"], res_moved["title"]])

    refute moved_dismissed["title"] in screened_titles

    dis_row =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "dis-2")

    assert dis_row.attention["outcome"] == "dismissed"

    new_row =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "dis-new")

    assert new_row.attention["outcome"] == "routed"
    assert Enum.any?(f.router_inputs.(), &String.contains?(inspect(&1), new_in_thread["url"]))
    refute Enum.any?(f.router_inputs.(), &String.contains?(inspect(&1), moved_dismissed["url"]))

    res_threads =
      Comma.OpenThreads.list(profile.id)
      |> Enum.filter(&(&1.url == res_orig["url"]))
      |> Map.new(&{&1.source_id, &1.status})

    assert res_threads["ca-out-pool"] == "resolved"
    assert res_threads["ca-out-pool-2"] == "open"

    # Real HomeMail.action(handled) extracts account_id to scope alias closing and OpenThread resolution.
    group = f.workspace["default_group_id"]
    {:ok, _ws, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    shared_old_url = "https://outlook.office.com/mail/hm-shared-old"
    due_future = DateTime.to_unix(DateTime.add(t_check, 3600, :second), :millisecond)

    for {sid, cur_key} <- [{"ca-out-pool", "hm-a-new"}, {"ca-out-pool-2", "hm-b-new"}] do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        id: SystemsRuntime.Proc.uuid(),
        profile_id: profile.id,
        source_id: sid,
        item_key: cur_key,
        toolkit: "outlook",
        url: "https://outlook.office.com/mail/#{cur_key}",
        app: "Outlook",
        title: cur_key,
        excerpt: cur_key,
        prompt_context: "",
        relationship: "in_your_mail_folder",
        facts: %{},
        provider_ids: %{"_prior_urls" => [shared_old_url]},
        fingerprint: "v3:#{cur_key}",
        baseline: false,
        attention: %{"outcome" => "deferred", "due_at" => due_future},
        first_seen_at: t_check,
        last_seen_at: t_check,
        changed_at: t_check
      })

      {:ok, :ok} =
        Comma.OpenThreads.upsert_assigned(profile.id, %{
          source_id: sid,
          toolkit: "outlook",
          thread_key: "outlook:hm-shared",
          summary: "Shared old obligation",
          url: shared_old_url,
          due_on: ~D[2026-12-24],
          evidence_at: t_check
        })
    end

    hm_key = SalixIM.MailInteraction.key("ca-out-pool", "th-hm-shared")

    {:ok, presented} =
      SalixIM.ConversationServer.mail_interaction(group, home, f.user["id"], ctx.agent_id, %{
        "action" => "present",
        "automatic" => true,
        "key" => hm_key,
        "request_id" => "present-hm-shared",
        "text" => "Shared old obligation",
        "subject" => "Shared old obligation",
        "account_id" => "ca-out-pool",
        "thread_id" => "th-hm-shared",
        "message_id" => "hm-msg-1",
        "source_url" => shared_old_url
      })

    assert {:ok, _} =
             CommaWeb.HomeMail.action(f.user, %{}, group, %{
               "action" => "handled",
               "key" => hm_key,
               "generation" => presented["generation"],
               "request_id" => "handled-hm-shared"
             })

    hm_a =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem,
        profile_id: profile.id,
        item_key: "hm-a-new"
      )

    hm_b =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem,
        profile_id: profile.id,
        item_key: "hm-b-new"
      )

    assert hm_a.attention["outcome"] == "resolved"
    assert hm_a.attention["due_at"] == nil
    assert hm_b.attention["outcome"] == "deferred"
    assert hm_b.attention["due_at"] == due_future

    hm_threads =
      Comma.OpenThreads.list(profile.id)
      |> Enum.filter(&(&1.url == shared_old_url))
      |> Map.new(&{&1.source_id, &1.status})

    assert hm_threads["ca-out-pool"] == "resolved"
    assert hm_threads["ca-out-pool-2"] == "open"
  end

  defp night_zone(now) do
    Enum.find(["Asia/Tokyo", "Europe/London", "America/Los_Angeles"], fn zone ->
      DateTime.shift_zone!(now, zone).hour in [22, 23, 0, 1, 2, 3, 4, 5, 6, 7, 8]
    end)
  end

  test "failed billing probes notify at T+8h even though the cooldown blocks enqueue between probes" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("901")])
    id = profile_id(f)
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    for hours <- [2, 6] do
      assert {:ok, %Oban.Job{} = job} = CommaWeb.ProactiveCheck.enqueue(id)
      assert {:cancel, :insufficient_credits} = run_probe(job)
      assert {:ok, :billing_cooldown} = CommaWeb.ProactiveCheck.enqueue(id)
      assert stall_notices(f) == []
      SystemsClock.advance(hours * 3_600_000)
    end

    assert {:ok, %Oban.Job{} = job} = CommaWeb.ProactiveCheck.enqueue(id)
    assert {:cancel, :insufficient_credits} = run_probe(job)
    assert [%{"metadata" => %{"proactive_stall_kind" => "billing"}}] = stall_notices(f)
    assert :ok = f.check.()
    assert [_] = stall_notices(f)
    assert DraftLLM.requests() == []
  end

  test "transport retries stay ungated and the exhausted probe notifies from the original enqueue time" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("902")])
    id = profile_id(f)
    DraftLLM.mode({:error_meta, %{"category" => "transport_error"}})
    assert {:ok, %Oban.Job{id: job_id} = job} = CommaWeb.ProactiveCheck.enqueue(id)

    for minutes <- [15, 30, 60, 120, 240, 360] do
      assert {:snooze, seconds} = run_probe(job)
      assert seconds == minutes * 60
      assert :none = CommaWeb.ProactiveCheck.provider_cooldown_state(id)
      assert {:ok, %Oban.Job{id: ^job_id}} = CommaWeb.ProactiveCheck.enqueue(id)
      assert stall_notices(f) == []
      SystemsClock.advance(seconds * 1000)
    end

    assert {:cancel, {:model_error, "transport_error"}} = run_probe(job)
    assert {:ok, :provider_cooldown} = CommaWeb.ProactiveCheck.enqueue(id)
    assert [%{"metadata" => %{"proactive_stall_kind" => "provider"}}] = stall_notices(f)

    assert %{"stalled_seconds" => elapsed} =
             CommaWeb.ProactiveCheck.Cooldowns.proactive_health(f.workspace, id)

    assert elapsed >= 825 * 60
  end

  test "a provider snooze carries an expired job's outage past pruning until a successful check" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("903")])
    id = profile_id(f)
    now = SystemsClock.utc_now()
    start_ms = DateTime.to_unix(DateTime.add(now, -30 * 3600), :millisecond)

    prior =
      Comma.Repo.insert!(%Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, -3 * 3600),
        meta: %{"provider_cancel_reason" => "http_401", "provider_since_ms" => start_ms}
      })

    DraftLLM.mode(
      {:error_meta, %{"status" => 503, "body" => "subscription accounts unavailable"}}
    )

    assert {:ok, %Oban.Job{} = job} = CommaWeb.ProactiveCheck.enqueue(id)
    assert {:snooze, 3600} = run_probe(job)
    assert [%{"metadata" => %{"proactive_stall_kind" => "provider"}}] = stall_notices(f)
    Comma.Repo.delete!(prior)

    assert %{since_at: since, state: "scheduled"} =
             CommaWeb.ProactiveCheck.provider_cooldown_state(id)

    assert DateTime.to_unix(since, :millisecond) == start_ms

    SystemsClock.advance(60_000)

    Comma.Repo.insert!(%Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => id},
      state: "completed",
      completed_at: SystemsClock.utc_now()
    })

    SystemsClock.advance(3_540_000)
    assert {:snooze, 3600} = run_probe(job)
    assert %{since_at: restarted} = CommaWeb.ProactiveCheck.provider_cooldown_state(id)
    assert DateTime.compare(restarted, now) == :gt
  end

  # Oban's test queue does not run a producer. Persist its claim and result on
  # the actual enqueued row, with the same virtual clock as the worker.
  defp run_probe(job) do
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

  defp stall_notices(f) do
    group = f.workspace["default_group_id"]
    {:ok, _, _, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group, home)
    Enum.filter(messages, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))
  end

  test "billing stalls are read-only in state and Notebook and notify Home once after six hours without a model call" do
    {user, workspace, profile, _} = generation_fixture!()
    group = workspace["default_group_id"]
    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)
    now = SystemsClock.utc_now()

    check = fn ->
      CommaWeb.ProactiveCheck.perform(%Oban.Job{args: %{"profile_id" => profile.id}, attempt: 1})
    end

    notices = fn ->
      {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group, home)
      Enum.filter(messages, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))
    end

    deny = fn seconds ->
      Comma.Repo.insert!(%Oban.Job{
        worker: "CommaWeb.ProactiveCheck",
        queue: "comma_external",
        args: %{"profile_id" => profile.id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, -seconds),
        errors: [%{"error" => "insufficient_credits"}]
      })
    end

    deny.(300)
    assert :ok = check.()
    assert notices.() == []

    first = deny.(6 * 3600)
    {:ok, status} = CommaWeb.HomeMail.status(user, %{}, group)

    assert %{
             "status" => "stalled",
             "kind" => "billing",
             "reason" => "insufficient_credits",
             "since_at" => since
           } = status["proactive_health"]

    assert since == DateTime.to_iso8601(first.cancelled_at)
    {:ok, en} = CommaWeb.ProactiveNotebook.render_for(workspace, user["id"], %{})
    assert en =~ "out of credits"
    assert en =~ Calendar.strftime(first.cancelled_at, "%m-%d %H:%M")
    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => "zh-CN"})
    {:ok, zh} = CommaWeb.ProactiveNotebook.render_for(workspace, user["id"], %{})
    assert zh =~ "额度不足"
    assert notices.() == []

    profile = Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: night_zone(now)))
    assert :ok = check.()
    assert notices.() == []
    Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: "UTC"))

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "quiet_window",
                 "quiet_until_at" => DateTime.to_unix(now, :millisecond) + 600_000,
                 "request_id" => "hold-stall"
               },
               ctx
             )

    assert :ok = check.()
    assert notices.() == []

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{"action" => "quiet_window", "clear" => true, "request_id" => "release-stall"},
               ctx
             )

    workers = for _ <- 1..2, do: SystemsRuntime.Task.async(check)
    assert [:ok, :ok] = SystemsRuntime.Task.await_many(workers, :infinity)
    assert [notice] = notices.()
    assert notice["metadata"]["proactive_stall_kind"] == "billing"
    assert notice["metadata"]["proactive_owner"] == user["id"]
    assert notice["delivery_filter"] == %{"participant_ids" => []}
    assert hd(notice["content"])["text"] =~ "充值"
    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => "en"})
    assert :ok = check.()
    assert [_] = notices.()
    assert DraftLLM.requests() == []

    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)

    assert {:ok, %{"proactive_health" => %{"status" => "ok"}}} =
             CommaWeb.HomeMail.status(user, %{}, group)

    {:ok, recovered} = CommaWeb.ProactiveNotebook.render_for(workspace, user["id"], %{})
    refute recovered =~ "out of credits"
  end

  test "ProactiveCheck stepped billing cooldown backs off 2h/6h/20h, blocks downstream enqueues and ingest, and resumes on verified credit recovery" do
    f = withdrawal_fixture!()
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])
    group = f.workspace["default_group_id"]
    now = SystemsClock.utc_now()

    baseline_scheduled =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous_meter) end)

    billing_err = [
      %{
        "attempt" => 1,
        "error" =>
          "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, :insufficient_credits}"
      }
    ]

    # 1) Stepped 2h -> 6h -> 20h cooldown (and meta["billing_streak"] survives earlier job pruning).
    insert_cancel = fn offset_s, meta ->
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, offset_s, :second),
        errors: billing_err,
        meta: meta
      }
      |> Comma.Repo.insert!()
    end

    # Streak 1 (30m ago): active for 1h30m more, expired at +2h.
    insert_cancel.(-30 * 60, %{})
    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) == 90 * 60

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(now, 90 * 60, :second)
           )

    # Streak 2 (two consecutive billing cancels): 6h from latest cancel.
    insert_cancel.(-10 * 60, %{})

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) ==
             6 * 3_600 - 10 * 60

    # Skipped completed job (pre-scheduled wakeup during cooldown) must NOT reset streak.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id, "wakeup" => true},
      state: "completed",
      completed_at: DateTime.add(now, -5 * 60, :second),
      meta: %{"billing_cooldown_skipped" => true}
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) ==
             6 * 3_600 - 10 * 60

    # Streak >= 3 via meta["billing_streak"] alone (simulating pruned older jobs): 20h (< 24h pruner).
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))

    insert_cancel.(-3_600, %{"billing_streak" => 3})
    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) == 19 * 3_600

    # 2) Portrait, glossary, open threads, and schedule_wakeup are suppressed during cooldown
    #    (unless bypass_billing_cooldown: true).
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker != "CommaWeb.ProactiveCheck"))

    assert {:ok, :billing_cooldown} = CommaWeb.MemberPortrait.enqueue(profile)
    assert {:ok, :billing_cooldown} = CommaWeb.MemberGlossary.enqueue(f.workspace["id"])
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(profile)
    assert {:ok, :billing_cooldown} = CommaWeb.ProactiveCheck.enqueue(profile.id)

    due_soon = DateTime.to_unix(DateTime.add(now, 60, :second), :millisecond)

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      id: SystemsRuntime.Proc.uuid(),
      profile_id: profile.id,
      source_id: f.account,
      item_key: "bc-wake-1",
      toolkit: "slack",
      url: "https://team.slack.com/archives/D1/p1",
      app: "Slack",
      title: "wake",
      excerpt: "wake",
      prompt_context: "",
      relationship: "awaiting_your_reply",
      facts: %{},
      provider_ids: %{},
      fingerprint: "fp-bc-wake",
      baseline: false,
      attention: %{"outcome" => "deferred", "due_at" => due_soon},
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    assert :ok =
             CommaWeb.ProactiveCheck.schedule_wakeup(
               profile.id,
               DateTime.to_unix(now, :millisecond)
             )

    refute Comma.Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state in ["available", "scheduled"]
             )
           )

    # 3) Pre-scheduled executing ProactiveCheck skips LLM calls, stamps billing_cooldown_skipped,
    #    and preserves the cooldown streak (default Noop metering returns :ok, NOT verified recovery).
    exec_job =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id, "wakeup" => true},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert :ok = CommaWeb.ProactiveCheck.perform(exec_job)
    assert Comma.Repo.get!(Oban.Job, exec_job.id).meta["billing_cooldown_skipped"] == true
    assert DraftLLM.requests() == []

    # 4) Periodic and webhook MemberSourceIngest skip external reads during cooldown and reschedule
    #    for at least the remaining cooldown.
    slack = SystemsRuntime.get_env(:comma_web, :member_slack_test)

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [f.approval.("991")])
    )

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "source_id" => f.account}
             })

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"group_id" => group, "user_id" => f.user["id"]}
             })

    assert f.pending.() == []

    scheduled_ingest =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    # Both `schedule_in` timestamps come from Oban's wall clock (baseline was +15m, skipped is +19h).
    assert DateTime.diff(scheduled_ingest.scheduled_at, baseline_scheduled.scheduled_at, :second) >=
             18 * 3_600

    assert scheduled_ingest.meta["billing_cooldown_scheduled"] == true

    # 5) Verified credit recovery ({:ok, %{allowed?: true}}) wakes the far-out ingest job on Home
    #    entry and resumes ingest + bypasses stale cooldown for downstream ProactiveCheck.
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    assert CommaWeb.ProactiveCheck.billing_recovered?(f.workspace)
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    woken = Comma.Repo.get!(Oban.Job, scheduled_ingest.id)
    assert woken.state == "available"

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"group_id" => group, "user_id" => f.user["id"]}
             })

    assert length(f.pending.()) == 1

    assert Comma.Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state == "available" and
                   fragment("?->>'profile_id' = ?", j.args, ^profile.id)
             )
           )

    # 6) A newer non-skipped completed check resets cooldown to zero.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id},
      state: "completed",
      completed_at: DateTime.add(now, 10, :second),
      meta: %{}
    }
    |> Comma.Repo.insert!()

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(now, 20, :second)
           )

    # 7) After cooldown expires (2h05m after streak 1), a new billing cancel stamps billing_streak = 2.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))
    insert_cancel.(-(2 * 3_600 + 300), %{"billing_streak" => 1})
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    probe_job =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert {:cancel, :insufficient_credits} = CommaWeb.ProactiveCheck.perform(probe_job)
    probe_meta = Comma.Repo.get!(Oban.Job, probe_job.id).meta
    assert probe_meta["billing_streak"] == 2
    assert is_integer(probe_meta["billing_denied_at_ms"])

    # In the gap between lock release and Oban persisting `cancelled`, peers still see the 6h cooldown.
    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) >= 6 * 3_600 - 5

    # 8) If persisting `billing_cooldown_skipped` updates 0 rows, perform returns an error instead
    #    of `:ok` so an unmarked `completed` row cannot reset the billing streak.
    fail_skip_job =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id, "wakeup" => true},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    SystemsRuntime.put_env(:comma_web, :bump_attempt_job_id, fail_skip_job.id)
    on_exit(fn -> SystemsRuntime.delete_env(:comma_web, :bump_attempt_job_id) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, BumpAttemptAndDeny)
    assert {:error, :meta_update_failed} = CommaWeb.ProactiveCheck.perform(fail_skip_job)
    SystemsRuntime.delete_env(:comma_web, :bump_attempt_job_id)

    # 9) Empty-error manual cancels strictly newer than the single billing cancel (55 > scan limit
    #    50) do not evict it from cooldown detection.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))
    insert_cancel.(-60, %{})

    for idx <- 1..55 do
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, -idx, :second),
        errors: [],
        meta: %{}
      }
      |> Comma.Repo.insert!()
    end

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, now)

    # 10) Unmarked scheduled ingest job (e.g. 60m webhook follower queued before async billing cancel)
    #     still wakes on Home entry after verified credit recovery.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.MemberSourceIngest"))

    {:ok, unmarked_ingest} =
      %{"group_id" => group, "user_id" => f.user["id"]}
      |> CommaWeb.MemberSourceIngest.new(schedule_in: 3_600, meta: %{})
      |> then(&Oban.insert(Comma.Oban, &1))

    assert unmarked_ingest.state == "scheduled"
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    assert Comma.Repo.get!(Oban.Job, unmarked_ingest.id).state == "available"

    # 11) When permanent reconnect backoff (24h) exceeds billing cooldown (2h), successor is NOT marked
    #     billing_cooldown_scheduled and Home entry does not shorten reconnect backoff on recovery.
    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberSourceIngest", "CommaWeb.ProactiveCheck"]
      )
    )

    insert_cancel.(-60, %{})
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    Comma.Repo.update_all(
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and s.source_id == ^f.account
      ),
      set: [
        failure: %{"class" => "reconnect", "message" => "401"},
        collected_at: DateTime.add(now, -20 * 3_600, :second),
        attempted_at: DateTime.add(now, -60, :second)
      ]
    )

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"group_id" => group, "user_id" => f.user["id"]}
             })

    reconnect_ingest =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    refute reconnect_ingest.meta["billing_cooldown_scheduled"] == true
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    assert Comma.Repo.get!(Oban.Job, reconnect_ingest.id).state == "scheduled"

    # 12) A single billing denial triggers at most one early Home-entry wake even when the
    #     recovered collection finds nothing pending (so no completed ProactiveCheck clears the
    #     old denial); only a newer denial (or a subsequent skipped cooldown successor) wakes again.
    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberSourceIngest", "CommaWeb.ProactiveCheck"]
      )
    )

    Comma.Repo.delete_all(
      from(i in Comma.Data.MemberSourceItem,
        where: i.profile_id == ^profile.id and i.item_key == "bc-wake-1"
      )
    )

    Comma.Repo.update_all(
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and s.source_id == ^f.account
      ),
      set: [failure: nil]
    )

    SystemsRuntime.put_env(:comma_web, :member_slack_test, Map.put(slack, :direct, []))
    denial_1 = insert_cancel.(-60, %{})
    denial_1_key = "#{denial_1.id}:#{denial_1.attempt}"
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)

    {:ok, deferred_ingest} =
      %{"group_id" => group, "user_id" => f.user["id"]}
      |> CommaWeb.MemberSourceIngest.new(
        schedule_in: 3_600,
        meta: %{"billing_cooldown_scheduled" => true}
      )
      |> then(&Oban.insert(Comma.Oban, &1))

    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    woken_1 = Comma.Repo.get!(Oban.Job, deferred_ingest.id)
    assert woken_1.state == "available"
    assert woken_1.meta["billing_recovered_denial_id"] == denial_1_key
    assert woken_1.meta["billing_cooldown_scheduled"] == false

    assert :ok = CommaWeb.MemberSourceIngest.perform(woken_1)

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^woken_1.id),
      set: [state: "completed", completed_at: now]
    )

    assert f.pending.() == []

    refute Comma.Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state in ["available", "scheduled"]
             )
           )

    successor_1 =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    assert successor_1.meta["billing_recovered_denial_id"] == denial_1_key

    # Second Home entry for the same denial must NOT pull the scheduled successor forward.
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    assert Comma.Repo.get!(Oban.Job, successor_1.id).state == "scheduled"

    # A newer billing denial allows one early wake again.
    denial_2 = insert_cancel.(-30, %{})
    denial_2_key = "#{denial_2.id}:#{denial_2.attempt}"
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    woken_2 = Comma.Repo.get!(Oban.Job, successor_1.id)
    assert woken_2.state == "available"
    assert woken_2.meta["billing_recovered_denial_id"] == denial_2_key

    # 13) Pre-check failures in ProactiveCheck do not clear an active billing cooldown streak:
    #     transient errors propagate for retry, and permanent ineligible exits confirm
    #     `billing_cooldown_skipped: true` before returning `:ok`.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))
    insert_cancel.(-60, %{"billing_streak" => 2})

    insert_exec = fn ->
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id, "wakeup" => true},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()
    end

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^f.workspace["id"]),
      set: [status: "provisioning"]
    )

    assert {:error, :workspace_provisioning} = CommaWeb.ProactiveCheck.perform(insert_exec.())

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^f.workspace["id"]),
      set: [status: "suspended"]
    )

    ineligible_job = insert_exec.()
    assert :ok = CommaWeb.ProactiveCheck.perform(ineligible_job)
    assert Comma.Repo.get!(Oban.Job, ineligible_job.id).meta["billing_cooldown_skipped"] == true

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^ineligible_job.id),
      set: [state: "completed", completed_at: DateTime.add(now, 5, :second)]
    )

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(
             profile.id,
             DateTime.add(now, 10, :second)
           ) >= 6 * 3_600 - 120

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^f.workspace["id"]),
      set: [status: "active"]
    )
  end

  test "MemberPortrait billing denial activates shared cooldown, binds attempt verification, suppresses pre-queued portrait/glossary runs, and dormant zero-source ingest skips background enqueues" do
    {user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    now = SystemsClock.utc_now()

    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous_meter) end)

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(sources: [], relevance_mode: "member")
      |> Comma.Repo.update()

    # Seed real evidence in `/memory/semantic/people.md` so BOTH MemberPortrait and MemberGlossary
    # invoke the LLM whenever not gated by billing cooldown (positive control).
    {:ok, people_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/people.md",
        "- Heyang Zhou: colleague\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "seed:people", %{}, [people_event],
        storage_authorized: true
      )

    grant_credits = fn tag ->
      {:ok, _grant} =
        BillingCore.Credits.issue_grant(%{
          repo: BillingCore.Repo,
          billing_account_id: workspace["billing_account_id"],
          credits: 100,
          valid_from: ~U[2026-06-17 00:00:00Z],
          expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
          source_type: "manual_contract",
          source_id: "billing-churn-#{tag}:#{workspace["id"]}",
          source_event_id: "billing-churn-#{tag}:#{workspace["id"]}",
          idempotency_key: "billing-churn-#{tag}:#{workspace["id"]}"
        })
    end

    revoke_credits = fn ->
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "UPDATE credit_grants SET status = 'revoked', updated_at = now() WHERE billing_account_id = $1",
        [workspace["billing_account_id"]]
      )
    end

    # 1) Attempt 1 of a MemberPortrait job succeeds with credits and stamps billing_verified for
    #    attempt 1, then stays executing (simulating timeout/crash before Oban persists completed).
    grant_credits.("initial")
    asked_before = length(DraftLLM.requests())

    retried_portrait =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.MemberPortrait",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert :ok = CommaWeb.MemberPortrait.perform(retried_portrait)
    assert length(DraftLLM.requests()) == asked_before + 1
    attempt1_meta = Comma.Repo.get!(Oban.Job, retried_portrait.id).meta
    assert attempt1_meta["billing_verified"] == true
    assert attempt1_meta["billing_verified_attempt"] == 1

    # 2) Revoking credits causes a real MemberPortrait billing denial that records
    #    billing_streak, billing_denied_at_ms, and billing_denied_attempt = 1.
    revoke_credits.()
    SystemsClock.advance(60_000)
    denied_now = SystemsClock.utc_now()

    denied_portrait =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.MemberPortrait",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: denied_now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             CommaWeb.MemberPortrait.perform(denied_portrait)

    denied_meta = Comma.Repo.get!(Oban.Job, denied_portrait.id).meta
    assert denied_meta["billing_streak"] == 1
    assert is_integer(denied_meta["billing_denied_at_ms"])
    assert denied_meta["billing_denied_attempt"] == 1

    # While still executing at attempt 1, peers immediately see the 2h cooldown.
    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, denied_now)

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, denied_now) ==
             2 * 3_600

    # If the executing row is retried at attempt 2, it does NOT self-match attempt 1's stale
    # executing denial timestamp.
    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^denied_portrait.id),
      set: [attempt: 2]
    )

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, denied_now)

    # Transition the denied job to cancelled (as Oban does on {:cancel, _}).
    portrait_cancel_err = [
      %{
        "attempt" => 1,
        "error" =>
          "** (Oban.PerformError) CommaWeb.MemberPortrait failed with {:cancel, {:billing_unavailable, %BillingCore.FeeControl.Decision{allowed?: false, reason: \"insufficient_credits\"}}}"
      }
    ]

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^denied_portrait.id),
      set: [
        attempt: 1,
        state: "cancelled",
        cancelled_at: denied_now,
        errors: portrait_cancel_err
      ]
    )

    SystemsClock.advance(15 * 60_000)
    cooldown_now = SystemsClock.utc_now()

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, cooldown_now)

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, cooldown_now) ==
             105 * 60

    assert {:ok, :billing_cooldown} = CommaWeb.MemberPortrait.enqueue(profile)
    assert {:ok, :billing_cooldown} = CommaWeb.MemberGlossary.enqueue(workspace["id"])

    # 3) Attempt 2 of the earlier-verified portrait job (carrying stale meta from attempt 1) and
    #    a pre-queued glossary job both skip cleanly during cooldown with 0 LLM calls despite the
    #    seeded people.md evidence; completing attempt 2 must NOT clear the newer cooldown.
    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [attempt: 2, attempted_at: cooldown_now]
    )

    retried_attempt2 = Comma.Repo.get!(Oban.Job, retried_portrait.id)

    prequeued_glossary =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.MemberGlossary",
        args: %{
          "workspace_id" => workspace["id"],
          "date" => Date.to_iso8601(DateTime.to_date(cooldown_now))
        },
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: cooldown_now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    asked_during_cooldown = length(DraftLLM.requests())
    assert :ok = CommaWeb.MemberPortrait.perform(retried_attempt2)
    assert :ok = CommaWeb.MemberGlossary.perform(prequeued_glossary)
    assert length(DraftLLM.requests()) == asked_during_cooldown

    # Even after attempt 2 completes strictly after the denial, stale attempt-1 verification
    # (`billing_verified_attempt == 1 != 2`) and unverified completions do NOT clear cooldown.
    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [state: "completed", completed_at: DateTime.add(cooldown_now, 10, :second)]
    )

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.MemberPortrait",
      args: %{"profile_id" => profile.id},
      state: "completed",
      attempt: 1,
      completed_at: DateTime.add(cooldown_now, 20, :second),
      meta: %{}
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(cooldown_now, 30, :second)
           )

    # 4) Once billing recovers, current-attempt verification runs the LLM, updates
    #    billing_verified_attempt to the current attempt, and clears cooldown; glossary also runs
    #    its LLM call (confirming the positive control for both pre-queued perform gates).
    grant_credits.("recovered")
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    SystemsClock.advance(60_000)
    recovered_now = SystemsClock.utc_now()

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [state: "executing", attempt: 3, attempted_at: recovered_now, completed_at: nil]
    )

    retried_attempt3 = Comma.Repo.get!(Oban.Job, retried_portrait.id)
    assert :ok = CommaWeb.MemberPortrait.perform(retried_attempt3)
    assert length(DraftLLM.requests()) == asked_during_cooldown + 1
    attempt3_meta = Comma.Repo.get!(Oban.Job, retried_portrait.id).meta
    assert attempt3_meta["billing_verified"] == true
    assert attempt3_meta["billing_verified_attempt"] == 3

    assert :ok = CommaWeb.MemberGlossary.perform(prequeued_glossary)
    assert length(DraftLLM.requests()) == asked_during_cooldown + 2

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [state: "completed", completed_at: DateTime.add(recovered_now, 10, :second)]
    )

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(recovered_now, 20, :second)
           )

    # 5) Zero-source activity gate:
    #    - Fresh Home conversation alone (even with no AuthSession) stays active.
    #    - Once both AuthSession and Home conversation are >7d inactive, skips background enqueues.
    #    - Recording a fresh AuthSession while Home is still >7d old re-enables background enqueues.
    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberPortrait", "CommaWeb.MemberGlossary"]
      )
    )

    Comma.Repo.delete_all(from(s in Comma.Accounts.AuthSession, where: s.user_id == ^user["id"]))

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    assert_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    assert_enqueued(worker: CommaWeb.MemberGlossary, args: %{"workspace_id" => workspace["id"]})

    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberPortrait", "CommaWeb.MemberGlossary"]
      )
    )

    SystemsClock.advance(8 * 86_400_000)
    later = SystemsClock.utc_now()

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    refute_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    refute_enqueued(worker: CommaWeb.MemberGlossary, args: %{"workspace_id" => workspace["id"]})

    # Recording a fresh AuthSession re-enables zero-source portrait/glossary enqueue.
    %Comma.Accounts.AuthSession{
      id: SystemsRuntime.Proc.uuid(),
      user_id: user["id"],
      token_hash: SystemsRuntime.Proc.random_bytes(32),
      session_source: "user_login",
      authenticated_at: later,
      last_seen_at: later,
      expires_at: DateTime.add(later, 86_400, :second),
      user_auth_epoch: 0,
      restricted: false
    }
    |> Comma.Repo.insert!()

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    assert_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    assert_enqueued(worker: CommaWeb.MemberGlossary, args: %{"workspace_id" => workspace["id"]})
  end

  defp authorized_preview(workspace, sources, href, source_id) do
    viewer = workspace["owner_user_id"] || "test-viewer"
    workspace = Map.put(workspace, "owner_user_id", viewer)
    CommaWeb.RecommendationLinkPreview.preview(workspace, sources, href, source_id, viewer)
  end

  # The toolkit's one consent receipt, or nil.
  defp consented(workspace_id, user_id, toolkit) do
    case Comma.MemberSourceConsents.toolkit_bindings(workspace_id, user_id, toolkit) do
      [] -> nil
      [receipt] -> receipt
    end
  end
end
