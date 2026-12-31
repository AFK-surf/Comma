defmodule SalixAgent.Tools.Schemas do
  @moduledoc """
  Per-tool input schemas — the single source of truth for what the LLM is
  told about each tool's arguments.

  Contract (enforced by `schemas_test.exs`): every registry tool has an entry
  here, every `required` field is a declared property, and the schema mirrors
  the dispatcher's actual validation — an argument is `required` exactly when
  the handler rejects a call without it. Property descriptions follow willow's
  Go `InputSchema`s where the port matches; fields willow defines but Salix
  does not read are deliberately absent.

  Schema-carrying registry entries may carry their own schema map directly in
  the registry tuple; other registry entries are listed here.

  This replaces the early shared "permissive schema" (a generic property
  bag), which let server-side validation and the model-visible contract
  drift — e.g. `env.exec` required `description` while the schema didn't even
  list `command`. `salix_llm` converters now require explicit schemas too, so
  a schemaless tool spec fails before it reaches a provider request.
  """

  @meeting_trigger_kinds ["decision", "publication", "deadline_fence"]
  @exec_description_max_length 19
  @interaction_locale %{
    "type" => "string",
    "enum" => ["en", "zh-CN"],
    "description" =>
      "Infer from the current dialogue: zh-CN for Chinese, en for English. Controls Telegram card labels and completion, not option text or client language."
  }
  @schemas %{
    # ---- runtime meta ----
    "help" => %{
      "type" => "object",
      "properties" => %{
        "tool" => %{
          "type" => "string",
          "description" => "Canonical tool name or dynamic operation id."
        }
      },
      "required" => ["tool"]
    },

    # ---- core (tools.ex @registry) ----
    "fs.write_file" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" =>
            "Visible file path to write. Supports ordinary VFS paths and writable session runtime files such as editable skills under /.runtime/skills."
        },
        "content" => %{"type" => "string", "description" => "File content (10MB cap)"},
        "if_match" => %{
          "type" => "string",
          "description" => "For /org files, require the ETag returned by fs.stat_file."
        }
      },
      "required" => ["path", "content"]
    },
    "fs.read_file" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" =>
            "File path to read. Supports VFS files and session runtime files such as /.runtime/compaction-recovery.md and /.runtime/skills."
        },
        "vision_query" => %{
          "type" => "string",
          "description" =>
            "Optional visual question for an image file. Omit vision_query on an image-capable model to receive the native image directly. When a vision describer is configured and vision_query is provided, the image and this question are sent to the auxiliary vision model and its text answer is returned: ask the exact question you need answered (such as exact text, UI state, object/brand/work/public-figure recognition, or specific visual details) rather than requesting only a generic appearance summary, and follow up with another vision_query if a needed visual detail is still missing. Omit vision_query on a text-only model for a general visual description. Image input requires declared image support or a configured vision describer."
        },
        "start_line" => %{
          "type" => "integer",
          "description" =>
            "1-based first line for a paged text read. Cannot be used with tail_lines. Omit start_line, num_lines, and tail_lines for normal full read behavior.",
          "minimum" => 1
        },
        "num_lines" => %{
          "type" => "integer",
          "description" =>
            "Maximum lines to return for a forward paged text read. Defaults to 200 when start_line or num_lines is provided and is capped at 2000. Cannot be used with tail_lines.",
          "minimum" => 1,
          "maximum" => 2_000
        },
        "tail_lines" => %{
          "type" => "integer",
          "description" =>
            "Read the last N lines of a text file. Cannot be used with start_line or num_lines. Large text results keep head and tail content and report omitted middle characters.",
          "minimum" => 1,
          "maximum" => 2_000
        }
      },
      "required" => ["path"]
    },
    "fs.list_files" => %{
      "type" => "object",
      "properties" => %{
        "prefix" => %{
          "type" => "string",
          "description" =>
            "Path prefix to list under. Use /org for the shared Organization Drive in a Team Workspace or CFT Swarm."
        }
      },
      "required" => []
    },
    "fs.delete_file" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Visible file path to delete (the body is retained)"
        }
      },
      "required" => ["path"]
    },
    "script.run" => %{
      "type" => "object",
      "properties" => %{
        "source" => %{
          "type" => "string",
          "description" =>
            "The C source of main.c: include \"spinfoam.h\", define SF_MAIN sf_i64 main(void), call tools with sf_host_call(\"salix.call\", {\"tool\": name, \"args\": {...}}, timeout_ms), set the return value with script.result {\"value\": ...}. See script.sdk."
        },
        "files" => %{
          "type" => "object",
          "description" =>
            "Optional additional headers: a map of relative file name to UTF-8 content (at most 32 files, 128 KiB in total). Never name a file spinfoam.h.",
          "additionalProperties" => %{"type" => "string"}
        }
      },
      "required" => ["source"]
    },
    "fs.edit_file" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Visible file path of the file to edit"},
        "old" => %{
          "type" => "string",
          "description" => "Existing text to find; only the first occurrence is replaced"
        },
        "new" => %{
          "type" => "string",
          # Without minLength 0 the shared required-param check rejects "".
          "minLength" => 0,
          "description" => "Replacement text (may be empty to delete)"
        }
      },
      "required" => ["path", "old", "new"]
    },
    "fs.copy_file" => %{
      "type" => "object",
      "properties" => %{
        "from" => %{"type" => "string", "description" => "Source visible file path"},
        "to" => %{"type" => "string", "description" => "Destination visible file path"}
      },
      "required" => ["from", "to"]
    },
    "fs.move_file" => %{
      "type" => "object",
      "properties" => %{
        "from" => %{"type" => "string", "description" => "Source visible file path"},
        "to" => %{"type" => "string", "description" => "Destination visible file path"}
      },
      "required" => ["from", "to"]
    },
    "fs.grep" => %{
      "type" => "object",
      "properties" => %{
        "pattern" => %{
          "type" => "string",
          "description" => "Regex pattern to search file contents for"
        },
        "prefix" => %{
          "type" => "string",
          "description" =>
            "Only search files whose visible path starts with this prefix; empty searches all files"
        }
      },
      "required" => ["pattern"]
    },
    "fs.glob" => %{
      "type" => "object",
      "properties" => %{
        "pattern" => %{
          "type" => "string",
          "description" =>
            "Glob pattern matched against full visible file paths, e.g. '**/*.md' ('*' = within one segment, '**' = across segments, '?' = one char)"
        }
      },
      "required" => ["pattern"]
    },
    "drive.status" => %{
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "additionalProperties" => false
    },
    "fs.stat_file" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Visible file path to stat; returns metadata"
        }
      },
      "required" => ["path"]
    },
    "web.search" => %{
      "type" => "object",
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" => "Specific and relevant search query for up-to-date web information"
        },
        "provider" => %{
          "type" => "string",
          "enum" => ["exa", "google"],
          "description" =>
            "Exa returns original URLs for web.read_pages. Google Search returns one answer with display-only citations. Omit to use the deployment default."
        },
        "type" => %{
          "type" => "string",
          "enum" => ["auto", "deep", "deep-lite", "fast"],
          "description" =>
            "Exa only. Use deep only if a focused search misses important sources and a broader search could help."
        },
        "include_text" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 1,
          "items" => %{"type" => "string", "minLength" => 1},
          "description" =>
            "Exa only. Require one phrase (1 to 100 UTF-8 bytes after trimming, no control characters)."
        },
        "max_age_hours" => %{
          "type" => "integer",
          "minimum" => -1,
          "maximum" => 8760,
          "description" =>
            "Exa only. Maximum cache age in hours. Use 0 for a live fetch or -1 for cache only."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 10,
          "description" =>
            "Requested sources (default 5). Google Search keeps all citations together, so the count can differ."
        },
        "include_domains" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 10,
          "items" => %{"type" => "string", "maxLength" => 253},
          "description" =>
            "DNS hostnames only. Google Search uses site: query operators and can cite other domains."
        },
        "exclude_domains" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 10,
          "items" => %{"type" => "string", "maxLength" => 253},
          "description" =>
            "DNS hostnames to exclude. Google Search uses -site: query operators without filtering individual citations. Do not combine with include_domains."
        },
        "start_published_date" => %{
          "type" => "string",
          "description" =>
            "YYYY-MM-DD UTC or ISO 8601 with time zone. Google Search uses after: with the UTC date. Check publication dates."
        }
      },
      "required" => ["query"]
    },
    # ---- async ops ----
    "wait_for" => %{
      "type" => "object",
      "properties" => %{
        "reason" => %{
          "type" => "string",
          "description" =>
            "Clear user-facing description of what information or event has not arrived yet."
        },
        "timeout_seconds" => %{
          "type" => "integer",
          "description" =>
            "How long to wait before the agent is automatically woken to re-evaluate. Defaults to 60. Only use longer waits, up to 1800 seconds, for clearly explained long-running monitoring or background work.",
          "minimum" => 1,
          "maximum" => 1800
        }
      },
      "required" => ["reason"]
    },
    "tool_call.get_status" => %{
      "type" => "object",
      "properties" => %{
        "tool_call_id" => %{
          "type" => "string",
          "description" => "The tool_call_id returned by the original tool call."
        }
      },
      "required" => ["tool_call_id"]
    },
    "tool_call.get_result" => %{
      "type" => "object",
      "properties" => %{
        "tool_call_id" => %{
          "type" => "string",
          "description" =>
            "Legacy lookup key returned by an asynchronous tool call. Provide exactly one of tool_call_id or result_ref."
        },
        "result_ref" => %{
          "type" => "string",
          "description" =>
            "Opaque session-owned reference from a stored-result capsule. Provide exactly one of result_ref or tool_call_id."
        },
        "offset" => %{
          "type" => "integer",
          "description" =>
            "Zero-based character offset into the stored result's JSON encoding. Use result_page.next_offset to continue an oversized result.",
          "minimum" => 0
        },
        "limit" => %{
          "type" => "integer",
          "description" =>
            "Requested maximum JSON characters in result_page.content. Defaults to 120000; the actual page may contain fewer characters so the fully serialized response stays within 120000 bytes.",
          "minimum" => 1,
          "maximum" => 120_000
        }
      },
      "required" => [],
      "oneOf" => [
        %{"required" => ["result_ref"]},
        %{"required" => ["tool_call_id"]}
      ]
    },
    "tool_call.cancel" => %{
      "type" => "object",
      "properties" => %{
        "tool_call_id" => %{
          "type" => "string",
          "description" => "The tool_call_id returned by the original tool call."
        },
        "reason" => %{
          "type" => "string",
          "description" => "Short reason why this tool call is no longer needed."
        }
      },
      "required" => ["tool_call_id"]
    },
    "question.request" => %{
      "type" => "object",
      "properties" => %{
        "locale" => @interaction_locale,
        "question" => %{"type" => "string"},
        "choices" => %{"type" => "array", "items" => %{"type" => "string"}, "maxItems" => 8},
        "timeout_seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 1800}
      },
      "required" => ["question", "locale"]
    },
    "permission.request" => %{
      "type" => "object",
      "properties" => %{
        "locale" => @interaction_locale,
        "capability" => %{
          "type" => "string",
          "description" =>
            "Protected capability to request, e.g. host_access. The session pauses as waiting until the user grants it."
        },
        "description" => %{
          "type" => "string",
          "description" => "Short description of the action needing approval"
        }
      },
      "required" => ["capability"]
    },
    "location.request" => %{
      "type" => "object",
      "properties" => %{
        "locale" => @interaction_locale,
        "reason" => %{
          "type" => "string",
          "description" => "Short user-facing reason for requesting location."
        },
        "timeout_seconds" => %{
          "type" => "integer",
          "description" => "Validity window. Defaults 600 seconds, max 1800.",
          "minimum" => 1,
          "maximum" => 1800
        }
      },
      "required" => ["reason"]
    },

    # ---- skills ----
    "skill.create" => %{
      "type" => "object",
      "properties" => %{
        "skill_id" => %{
          "type" => "string",
          "description" => "Stable lower-case skill id used in /.runtime/skills/<skill_id>/."
        },
        "name" => %{
          "type" => "string",
          "description" => "Human-readable skill name."
        },
        "description" => %{
          "type" => "string",
          "description" => "Short description shown in the skill index."
        },
        "content" => %{
          "type" => "string",
          "description" =>
            "Optional initial SKILL.md content. If omitted, a minimal SKILL.md is created."
        }
      },
      "required" => ["skill_id", "name"]
    },
    "skill.copy" => %{
      "type" => "object",
      "properties" => %{
        "source_skill_id" => %{
          "type" => "string",
          "description" => "Visible skill id to copy."
        },
        "skill_id" => %{
          "type" => "string",
          "description" => "New lower-case skill id."
        },
        "name" => %{
          "type" => "string",
          "description" => "New display name for the copied editable skill."
        },
        "description" => %{
          "type" => "string",
          "description" => "Optional new description. Defaults to the source description."
        }
      },
      "required" => ["source_skill_id", "skill_id", "name"]
    },
    "skill.delete" => %{
      "type" => "object",
      "properties" => %{
        "skill_id" => %{
          "type" => "string",
          "description" => "Skill id to delete."
        }
      },
      "required" => ["skill_id"]
    },

    # ---- web ----
    "web.read_pages" => %{
      "type" => "object",
      "properties" => %{
        "urls" => %{
          "type" => ["array", "string"],
          "items" => %{"type" => "string"},
          "examples" => [["https://example.com"]],
          "description" =>
            "Array of URLs to fetch contents from. Maximum 10 URLs per request. A comma-separated string is also accepted."
        },
        "url" => %{
          "type" => "string",
          "description" => "Single URL to fetch; alternative to urls."
        }
      },
      "anyOf" => [%{"required" => ["urls"]}, %{"required" => ["url"]}]
    },
    "script.sdk" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{},
      "required" => []
    },
    "script.run_file" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Path to the C source file (main.c) to compile and run"
        },
        "env" => %{
          "type" => "array",
          "description" =>
            "Key-value string entries the program reads from its config: sf_json_get(sf_json_get(sf_config(), \"env\"), name)",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "name" => %{
                "type" => "string",
                "description" => "Entry name, e.g. USER_ID"
              },
              "value" => %{
                "type" => "string",
                "description" => "String value exposed at config.env[name]"
              }
            },
            "required" => ["name", "value"]
          }
        }
      },
      "required" => ["path"]
    },
    "web.http_request" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "url" => %{
          "type" => "string",
          "description" =>
            "Absolute http or https URL of the API endpoint. No user:password part; only public hosts are reachable unless via_tailnet or tailcat is set."
        },
        "method" => %{
          "type" => "string",
          "enum" => ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"],
          "description" => "HTTP method (default GET)."
        },
        "query" => %{
          "type" => "object",
          "description" =>
            "Query parameters appended to the URL, name to string/number/boolean value. Values may contain ${ENV_VAR} placeholders resolved from credential_env.",
          "additionalProperties" => %{"type" => ["string", "number", "boolean"]}
        },
        "headers" => %{
          "type" => "object",
          "description" =>
            "Request headers, name to value (at most 32). host, content-length, transfer-encoding, connection and proxy-* cannot be set. accept defaults to application/json. Values may contain ${ENV_VAR} placeholders resolved from credential_env, e.g. {\"authorization\": \"Bearer ${GH_TOKEN}\"}.",
          "additionalProperties" => %{"type" => ["string", "number", "boolean"]}
        },
        "body" => %{
          "description" =>
            "Request body. An object, array, number or boolean is sent JSON-encoded as application/json. A string is sent verbatim (set content-type in headers for anything but text/plain). Omit or pass null for no body. At most 1 MiB encoded."
        },
        "credential_env" => %{
          "type" => "array",
          "description" =>
            "Group-scoped OAuth credentials this request may use, the same references env.exec takes. Each entry binds one env_var name to a credential; write ${env_var} in a header or query value to insert it. The model never sees secret values.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "env_var" => %{
                "type" => "string",
                "description" => "Placeholder name used in headers or query, e.g. GH_TOKEN"
              },
              "provider" => %{
                "type" => "string",
                "description" => "OAuth provider name, e.g. github, linear, notion"
              },
              "alias" => %{
                "type" => "string",
                "description" => "Group-scoped alias chosen during authorization"
              },
              "value" => %{
                "type" => "string",
                "description" =>
                  "Credential value to insert: access_token, or for a secret with fields the field's name"
              }
            },
            "required" => ["env_var", "provider", "alias", "value"]
          }
        },
        "timeout_ms" => %{
          "type" => "integer",
          "description" =>
            "Time to wait for the response, 1000 to 60000 milliseconds (default 20000)."
        },
        "max_response_bytes" => %{
          "type" => "integer",
          "minimum" => 256,
          "maximum" => 262_144,
          "description" =>
            "Read at most this many bytes of the response body, 256 to 262144 (default 262144). A longer body is cut there and the result says truncated: true, with the start of the body as body_text. A background loop that only needs the start of a page (a version, the newest entry) passes a small cap such as 4096, so its result stays small and does not change when only the rest of the page does."
        },
        "via_tailnet" => %{
          "type" => "boolean",
          "description" =>
            "Send the request to a device in the Group's tailnet: the URL host is a MagicDNS name or Tailscale address from tailnet.peers."
        },
        "tailcat" => %{
          "type" => "string",
          "maxLength" => 2048,
          "description" =>
            "A Tailcat address (tc...) or a DNS name with a tailcat= TXT record: the request goes to the URL's port on that Tailcat server, and the URL host only names the Host header. Not with via_tailnet."
        }
      },
      "required" => ["url"]
    },

    # ---- peers / environments ----
    "meeting.preparation.start_research" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        "worker_agent_id" => %{"type" => "string"}
      },
      "required" => ["meeting_plan_id", "dispatch_revision"]
    },
    "meeting.preparation.open_trigger" => %{
      "type" => "object",
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "trigger_kind" => %{"type" => "string", "enum" => @meeting_trigger_kinds},
        "dispatch_revision" => %{"type" => "string"}
      },
      "required" => ["meeting_plan_id", "trigger_kind", "dispatch_revision"]
    },
    "meeting.preparation.record_decision" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        "decision" => %{"type" => "string", "enum" => ["required", "not_required"]},
        "baseline" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "scope" => %{"type" => "string", "minLength" => 1, "maxLength" => 500},
            "known_facts" => %{
              "type" => "array",
              "maxItems" => 8,
              "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 500}
            },
            "gaps" => %{
              "type" => "array",
              "maxItems" => 8,
              "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 500}
            }
          },
          "required" => ["known_facts", "gaps"]
        }
      },
      "required" => ["meeting_plan_id", "dispatch_revision", "decision", "baseline"]
    },
    "meeting.preparation.publish_report" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        "report" => %{"type" => "string", "minLength" => 1, "maxLength" => 16_000}
      },
      "required" => ["meeting_plan_id", "dispatch_revision", "report"]
    },
    "meeting.preparation.personal_context" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        "cursor" => %{"type" => ["integer", "null"], "minimum" => 0, "maximum" => 2_147_483_647}
      },
      "required" => ["meeting_plan_id", "dispatch_revision"]
    },
    "meeting.preparation.read_status" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"}
      },
      "required" => ["meeting_plan_id", "dispatch_revision"]
    },
    "meeting.preparation.read_recipient" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        "user_id" => %{"type" => "string", "pattern" => "^[UW][A-Z0-9]+$"}
      },
      "required" => ["meeting_plan_id", "dispatch_revision", "user_id"]
    },
    "meeting.preparation.publish_personal_report" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        "connect_id" => %{"type" => "string"},
        "user_id" => %{"type" => "string"},
        "report" => %{"type" => "string", "minLength" => 0, "maxLength" => 4_000},
        "sources" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 32,
          "uniqueItems" => true,
          "items" => %{"type" => "string", "pattern" => "^[^#]+(#[0-9]+)?$"},
          "description" =>
            "The read_recipient and read_shared_source results this report uses, as their tool call ids, with #<index> for one message of a page."
        }
      },
      "required" => [
        "meeting_plan_id",
        "dispatch_revision",
        "connect_id",
        "user_id",
        "report",
        "sources"
      ]
    },
    "meeting.preparation.read_shared_source" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_plan_id" => %{"type" => "string"},
        "dispatch_revision" => %{"type" => "string"},
        # A Slack channel (`C…`) or a Feishu/Lark chat (`oc_…`).
        "channel" => %{"type" => "string", "pattern" => "^(C[A-Z0-9]+|oc_[A-Za-z0-9_-]+)$"},
        "operation" => %{
          "type" => "string",
          "enum" => ["history", "replies", "search", "file", "recent_meetings"]
        },
        "file_id" => %{"type" => "string", "pattern" => "^F[A-Z0-9]+$"},
        "query" => %{"type" => "string", "maxLength" => 2000},
        "ts" => %{"type" => "string"},
        "cursor" => %{"type" => ["string", "null"], "maxLength" => 1024},
        "oldest" => %{"type" => "string"},
        "latest" => %{"type" => "string"},
        # Feishu/Lark: replies name the thread; pages continue by page_token.
        "thread_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
        "page_token" => %{"type" => ["string", "null"], "maxLength" => 1024},
        "start_time" => %{"type" => "string", "pattern" => "^[0-9]{1,12}$"},
        "end_time" => %{"type" => "string", "pattern" => "^[0-9]{1,12}$"}
      },
      "required" => ["meeting_plan_id", "dispatch_revision", "channel", "operation"]
    },
    "daily_brief.set_time" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "brief" => %{"type" => "string", "enum" => ["mine", "team"]},
        "time" => %{"type" => "string", "pattern" => "^([01][0-9]|2[0-3]):[0-5][0-9]$"}
      },
      "required" => ["brief", "time"]
    },
    "daily_brief.set_channel" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "channel" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "mode" => %{
          "type" => "string",
          "enum" => ["follow", "follow_with_bots", "ignore", "default"]
        }
      },
      "required" => ["channel", "mode"]
    },
    "daily_brief.set_project" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "term" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
        "mode" => %{"type" => "string", "enum" => ["add", "remove"]}
      },
      "required" => ["term", "mode"]
    },
    "daily_brief.set_github" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "login" => %{"type" => "string", "maxLength" => 40}
      },
      "required" => ["login"]
    },
    "daily_brief.set_profile" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "kind" => %{"type" => "string", "enum" => ["role", "duty", "exclusion"]},
        "value" => %{
          "type" => "string",
          "maxLength" => 128,
          "description" =>
            "Short atomic title or domain term (for example 'iOS Lead', 'AWS billing', or '财务报销'), not a full negation sentence."
        },
        "mode" => %{"type" => "string", "enum" => ["add", "remove"]}
      },
      "required" => ["kind", "value", "mode"]
    },
    "meeting.settings.get_destination" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{},
      "required" => []
    },
    "meeting.settings.set_destination" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "platform" => %{"type" => "string", "enum" => ["slack", "feishu", "lark"]},
        "connect_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
        "chat_or_channel_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
      },
      "required" => ["platform"]
    },
    "meeting.preparation.set_personal_reminders" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{"enabled" => %{"type" => "boolean"}},
      "required" => ["enabled"]
    },
    "meeting.join" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meet_url" => %{
          "type" => "string",
          "description" =>
            "Optional Google Meet URL copied from the current human message or its exact bounded thread. The server rejects URLs outside that source."
        }
      },
      "required" => []
    },
    "meeting.leave" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_id" => %{
          "type" => "string",
          "minLength" => 1,
          "description" =>
            "Optional meeting_id to leave. Omit to leave the Group's sole active meeting."
        }
      },
      "required" => []
    },
    "meeting.read_summary_materials" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_id" => %{"type" => "string", "minLength" => 1},
        "request_id" => %{"type" => "string", "minLength" => 1},
        "field" => %{
          "type" => "string",
          "enum" => ["transcript", "captions_transcript", "asr_transcript"]
        },
        "offset" => %{"type" => "integer", "minimum" => 0}
      },
      "required" => ["meeting_id", "request_id"]
    },
    "meeting.submit_summary" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_id" => %{"type" => "string", "minLength" => 1},
        "request_id" => %{"type" => "string", "minLength" => 1},
        "summary" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" =>
            Map.merge(
              Map.new(~w(attendees key_points decisions open_questions blockers), fn field ->
                {field, %{"type" => "array", "maxItems" => 200, "items" => %{"type" => "string"}}}
              end),
              %{
                "title" => %{"type" => "string", "minLength" => 1},
                "timeline" => %{
                  "type" => "array",
                  "maxItems" => 200,
                  "items" => %{
                    "type" => "object",
                    "additionalProperties" => false,
                    "properties" => %{
                      "time" => %{"type" => "string"},
                      "summary" => %{"type" => "string"}
                    },
                    "required" => ["time", "summary"]
                  }
                },
                "action_items" => %{
                  "type" => "array",
                  "maxItems" => 200,
                  "items" => %{
                    "type" => "object",
                    "additionalProperties" => false,
                    "properties" =>
                      Map.new(~w(description owner deadline), &{&1, %{"type" => "string"}}),
                    "required" => ["description", "owner", "deadline"]
                  }
                }
              }
            ),
          "required" =>
            ~w(title attendees timeline key_points action_items decisions open_questions blockers)
        }
      },
      "required" => ["meeting_id", "request_id", "summary"]
    },
    "meeting.get" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "meeting_id" => %{"type" => "string", "minLength" => 1}
      },
      "required" => ["meeting_id"]
    },
    "calendar.list_items" => %{
      "type" => "object",
      "properties" => %{
        "calendar_id" => %{"type" => "string"},
        "range_start_ms" => %{"type" => "integer", "description" => "Inclusive UTC Unix ms."},
        "range_end_ms" => %{"type" => "integer", "description" => "Exclusive UTC Unix ms."},
        "object_type" => %{"type" => "string", "enum" => ["event", "task"]},
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 200}
      },
      "required" => ["calendar_id", "range_start_ms", "range_end_ms"]
    },
    "calendar.get_item" => %{
      "type" => "object",
      "properties" => %{
        "calendar_id" => %{"type" => "string"},
        "calendar_item_id" => %{"type" => "string"},
        "occurrence_ref" => %{"type" => "object", "description" => "Optional OccurrenceRef."}
      },
      "required" => ["calendar_id", "calendar_item_id"]
    },
    "calendar.update_context" => %{
      "type" => "object",
      "properties" => %{
        "calendar_id" => %{"type" => "string"},
        "occurrence_ref" => %{"type" => "object"},
        "expected_revision" => %{"type" => "integer", "minimum" => 0},
        "objective" => %{"type" => "string"},
        "background" => %{"type" => "string"},
        "agenda" => %{"type" => "array", "items" => %{"type" => "string"}},
        "questions" => %{"type" => "array", "items" => %{"type" => "string"}},
        "resource_refs" => %{"type" => "array", "items" => %{"type" => "object"}}
      },
      "required" => ["calendar_id", "occurrence_ref", "expected_revision"]
    },
    "calendar.create_event" => %{
      "type" => "object",
      "properties" => %{
        "title" => %{"type" => "string", "description" => "Event title."},
        "start" => %{
          "type" => "string",
          "description" => "Local wall time with no offset, e.g. 2026-08-27T19:00:00."
        },
        "time_zone" => %{"type" => "string", "description" => "IANA time zone, e.g. Asia/Tokyo."},
        "duration" => %{
          "type" => "string",
          "description" => "Optional ISO-8601 duration, e.g. PT30M. Defaults to PT30M."
        },
        "attendees" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "properties" => %{"display_name" => %{"type" => "string"}},
            "required" => ["display_name"]
          },
          "description" => "Optional attendee display names. Names are not identities or grants."
        }
      },
      "required" => ["title", "start", "time_zone"]
    },
    "calendar.issue_feed_link" => %{
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "additionalProperties" => false
    },
    "env.exec" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Owning device_id from device.list or device.get, or a station device_id (station:<id>) from station.list; required for device operations."
        },
        "environment" => %{
          "type" => "string",
          "description" =>
            "Stable environment_id from device.get (required). From a Task's own sandbox, self with device_id self is that sandbox."
        },
        "command" => %{"type" => "string", "description" => "Shell command to execute"},
        "shell" => %{
          "type" => "string",
          "enum" => ["sh", "powershell"],
          "description" =>
            "The shell that runs the command (default: sh; Git Bash on Windows). powershell: PowerShell, for a Windows device."
        },
        "description" => %{
          "type" => "string",
          "description" =>
            "Short status the user sees while the command runs, written in the user's language as an ongoing action, such as \"Checking logs\" (under 20 characters). Chat clients show it instead of a generic label.",
          "maxLength" => @exec_description_max_length
        },
        "working_dir" => %{
          "type" => "string",
          "description" => "Working directory (default: station root)"
        },
        "timeout" => %{"type" => "integer", "description" => "Timeout in seconds (default: 120)"},
        "credential_env" => %{
          "type" => "array",
          "description" =>
            "Environment variables to inject from group-scoped OAuth credentials. Each item maps one concrete env_var to a credential reference. The model never sees secret values.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "env_var" => %{
                "type" => "string",
                "description" => "Environment variable name to set, e.g. GH_TOKEN"
              },
              "provider" => %{
                "type" => "string",
                "description" => "OAuth provider name, e.g. github, linear, notion"
              },
              "alias" => %{
                "type" => "string",
                "description" => "Group-scoped alias chosen during authorization"
              },
              "value" => %{
                "type" => "string",
                "description" =>
                  "Credential value to inject: access_token, client_id for the app's public id, or for a secret with fields the field's name"
              }
            },
            "required" => ["env_var", "provider", "alias", "value"]
          }
        }
      },
      "required" => ["device_id", "environment", "command", "description"]
    },
    "env.process_list" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Owning device_id from device.list or device.get, or a station device_id (station:<id>) from station.list; required for device operations."
        },
        "environment" => %{
          "type" => "string",
          "description" => "Stable environment_id from device.get."
        }
      },
      "required" => ["device_id", "environment"]
    },
    "env.process_write" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Owning device_id from device.list or device.get, or a station device_id (station:<id>) from station.list; required for device operations."
        },
        "environment" => %{
          "type" => "string",
          "description" => "Stable environment_id from device.get."
        },
        "process_name" => %{
          "type" => "string",
          "description" => "Name of the long-lived process to write to."
        },
        "data" => %{"type" => "string", "description" => "Text to write to stdin."},
        "append_newline" => %{
          "type" => "boolean",
          "description" => "When true, append a newline after data."
        }
      },
      "required" => ["device_id", "environment", "process_name", "data"]
    },
    "env.process_tail" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Owning device_id from device.list or device.get, or a station device_id (station:<id>) from station.list; required for device operations."
        },
        "environment" => %{
          "type" => "string",
          "description" => "Stable environment_id from device.get."
        },
        "process_name" => %{
          "type" => "string",
          "description" => "Name of the long-lived process to read from."
        },
        "from_offset" => %{
          "type" => "integer",
          "description" => "Optional byte offset to resume from."
        },
        "max_bytes" => %{
          "type" => "integer",
          "description" => "Maximum bytes to return."
        },
        "tail_bytes" => %{
          "type" => "integer",
          "description" => "Read from the end when no offset is known."
        },
        "wait_seconds" => %{
          "type" => "integer",
          "description" => "Optional long-poll wait for new output."
        }
      },
      "required" => ["device_id", "environment", "process_name"]
    },
    "env.copy" => %{
      "type" => "object",
      "properties" => %{
        "src_device_id" => %{
          "type" => "string",
          "description" =>
            "Required when src_environment is remote (a station uses station:<id>); omit for vfs."
        },
        "dst_device_id" => %{
          "type" => "string",
          "description" =>
            "Required when dst_environment is remote (a station uses station:<id>); omit for vfs."
        },
        "src_environment" => %{
          "type" => "string",
          "description" => "Source environment_id; use vfs for agent-owned files"
        },
        "src_path" => %{"type" => "string", "description" => "Source file path"},
        "dst_environment" => %{
          "type" => "string",
          "description" => "Destination environment_id; use vfs for agent-owned files"
        },
        "dst_path" => %{"type" => "string", "description" => "Destination file path"},
        "src_agent_id" => %{
          "type" => "string",
          "description" =>
            "Optional group-local Agent id owning the SOURCE vfs (discover with agent.list). Valid only when src_environment is vfs. Defaults to the calling agent."
        },
        "dst_agent_id" => %{
          "type" => "string",
          "description" =>
            "Optional group-local Agent id owning the DESTINATION vfs (discover with agent.list). Valid only when dst_environment is vfs. Defaults to the calling agent."
        }
      },
      "required" => ["src_environment", "src_path", "dst_environment", "dst_path"]
    },
    "device.list" => %{
      "type" => "object",
      "properties" => %{
        "cursor" => %{
          "type" => "string",
          "description" => "Opaque next_cursor from the previous page."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 100,
          "description" => "Devices per page; defaults to 20."
        }
      },
      "required" => []
    },
    "device.get" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" => "Stable device_id returned by participant status or device.list."
        }
      },
      "required" => ["device_id"]
    },
    "device.screens" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" => "The computer's device_id from device.list or device.get."
        },
        "environment" => %{
          "type" => "string",
          "description" => "Stable environment_id of that computer from device.get."
        }
      },
      "required" => ["device_id", "environment"]
    },
    "device.find_files" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Use a known device_id directly. Use device.list only if the device is unknown."
        },
        "environment" => %{
          "type" => "string",
          "description" =>
            "Omit to use the computer's only non-VFS environment. If several exist, pass the target environment_id."
        },
        "query" => %{
          "type" => "string",
          "maxLength" => 160,
          "description" =>
            "Optional filename search text (up to 160 UTF-8 bytes). Omit or pass empty string to list recently modified files."
        },
        "kind" => %{
          "type" => "string",
          "enum" => ["any", "image", "document", "screenshot", "video", "audio"],
          "description" => "Optional file kind filter; defaults to any."
        },
        "recent_hours" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 8760,
          "description" => "Optional lookback window in hours (1..8760)."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 20,
          "description" =>
            "Maximum number of file metadata matches to return (1..20; defaults to 8)."
        }
      },
      "required" => ["device_id"]
    },
    "env.computer_use" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Owning device_id from device.list or device.get; required for device operations."
        },
        "environment" => %{
          "type" => "string",
          "description" =>
            "Stable environment_id from device.get. Omit it to use the device's one computer_use_tool environment; pass it when the device has several."
        },
        "action" => %{
          "type" => "string",
          "description" =>
            "Computer-use action name. action=help returns optional mode guidance; action=start begins a session."
        },
        "thinking" => %{
          "type" => "string",
          "description" =>
            "Optional concise visible progress text for this same action. Prefer passing this alongside the action instead of making a separate thinking call."
        },
        "args" => %{
          "description" =>
            "Action-specific arguments. The exact keys and types are described by action=help and the active mode."
        }
      },
      "required" => ["action"]
    },
    "env.android" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "Owning device_id from device.list or device.get; required for device operations."
        },
        "environment" => %{
          "type" => "string",
          "description" =>
            "Stable environment_id whose capabilities include android_device_tool=true."
        },
        "profile" => %{
          "type" => "string",
          "description" =>
            "Installed profile id from device.get, for a station-hosted emulator. Start defaults to the administrator's default profile. Every leased action must retain the profile returned by start."
        },
        "target" => %{
          "type" => "string",
          "description" =>
            "For a computer's own device (capabilities.android.mode=device): the device to start a lease on, as action=status lists it (android:<serial>). A phone needs its owner's consent in this conversation the first time."
        },
        "action" => %{
          "type" => "string",
          "enum" =>
            ~w(start status observe tap swipe type key launch clipboard_get clipboard_set install push pull diagnose end)
        },
        "lease_id" => %{"type" => "string"},
        "lease_seconds" => %{
          "type" => "integer",
          "minimum" => 60,
          "maximum" => 3600,
          "description" => "Requested lease duration; the tenant maximum may shorten it."
        },
        "lease_epoch" => %{"type" => "integer", "minimum" => 1},
        "observation_id" => %{"type" => "integer", "minimum" => 1},
        "args" => %{
          "type" => "object",
          "description" =>
            "Bounded action-specific arguments such as ref, coordinates, text, package, staging_name, source_path, or guest_path. On a computer's own device: tap {x, y}, swipe {from: [x, y], to: [x, y], duration_ms?}, type {text}, key {key: home, back, enter, delete, tab, app_switch, wakeup, ...}, launch {package}, in pixels of the latest observe screenshot."
        }
      },
      "required" => ["device_id", "environment", "action"]
    },
    "env.screen" => %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{
          "type" => "string",
          "description" =>
            "The computer's device_id: the <device> of a comma:screen/<device>/<screen> link, or from device.list."
        },
        "environment" => %{
          "type" => "string",
          "description" =>
            "Stable environment_id of that device whose capabilities include screen_device_tool=true (device.get)."
        },
        "target" => %{
          "type" => "string",
          "description" =>
            "For start: the simulator, simulator:<udid> as status lists it (the <screen> of a comma:screen link, URL-decoded). The computer's owner allows this chat on a card the first time."
        },
        "action" => %{
          "type" => "string",
          "enum" => ~w(status start observe tap swipe type key end)
        },
        "lease_id" => %{"type" => "string"},
        "lease_epoch" => %{"type" => "integer", "minimum" => 1},
        "lease_seconds" => %{"type" => "integer", "minimum" => 60, "maximum" => 3600},
        "args" => %{
          "type" => "object",
          "description" =>
            "In pixels of the latest observe screenshot: tap {x, y}, swipe {from: [x, y], to: [x, y], duration_ms?}, type {text}, key {key: home, app_switcher, lock, keyboard, enter, delete, tab, escape, space, up, down, left, right}."
        }
      },
      "required" => ["device_id", "environment", "action"]
    },

    # ---- IM providers ----
    "im.connects_list" => %{
      "type" => "object",
      "properties" => %{
        "provider" => %{
          "type" => "string",
          "description" =>
            "Optional provider id. Omit to list every connect visible to this agent."
        }
      },
      "required" => []
    },
    "im.provider_apis_list" => %{
      "type" => "object",
      "properties" => %{
        "provider" => %{
          "type" => "string",
          "description" => "Provider id (optional when connect_id is provided)."
        },
        "connect_id" => %{
          "type" => "string",
          "description" =>
            "Optional connect_id used to scope returned operation ids to one visible connect (infers provider when omitted)."
        }
      }
    },
    # ---- schedules ----
    "schedule.create" => %{
      "type" => "object",
      "properties" => %{
        "prompt" => %{
          "type" => "string",
          "description" => "Prompt to execute when the schedule fires."
        },
        "title" => %{
          "type" => "string",
          "description" =>
            "Optional. What the schedule reminds of, in the asker's words, at most 80 characters " <>
              "(for example 周报提醒 · 全员). The confirmation the asker gets shows it."
        },
        "own_work" => %{
          "type" => "boolean",
          "description" =>
            "Optional. True for a one-shot follow-up or deferred checkback of your own that nobody asked for " <>
              "(for example, re-checking an unanswered group question in 5-10 minutes). " <>
              "Requires one-shot run_at and dedupe_key. No confirmation is sent and no person's identity is bound."
        },
        "dedupe_key" => %{
          "type" => "string",
          "description" =>
            "Optional stable key for idempotent deduplication (at most 200 characters). " <>
              "Required when own_work: true (for example, 'checkback:<channel>:<thread_ts>')."
        },
        "target_widget_id" => %{
          "type" => "string",
          "description" =>
            "Optional HomeWidget ID in the same workspace that exclusively owns this schedule. " <>
              "When set, the server stamps owned_by_widget_id so archiving the widget pauses and later reaps the schedule."
        },
        "replace_schedule_id" => %{
          "type" => "string",
          "description" =>
            "Optional existing schedule ID owned by target_widget_id to atomically replace when the widget already has an active or paused schedule. Requires expected_revision."
        },
        "expected_revision" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" =>
            "Positive integer HomeWidget revision fence on target_widget_id. Required when replace_schedule_id is set; optional otherwise."
        },
        "interval_minutes" => %{
          "type" => "integer",
          "description" =>
            "Positive integer interval in minutes between runs. " <>
              "Provide exactly one of interval_minutes, cron, or run_at.",
          "minimum" => 1
        },
        "cron" => %{
          "type" => "string",
          "description" =>
            "Standard 5-field cron expression ('min hour day-of-month month day-of-week'), " <>
              "e.g. '0 9 * * 1-5' for 09:00 on weekdays. Evaluated in 'timezone'. " <>
              "Provide exactly one of interval_minutes, cron, or run_at."
        },
        "run_at" => %{
          "type" => "string",
          "format" => "date-time",
          "description" =>
            "RFC3339 timestamp with timezone for one execution, for example 2026-07-20T09:50:00+08:00. Write it in the asker's own UTC offset. The schedule is deleted after successful delivery. Provide exactly one of run_at, interval_minutes, or cron."
        },
        "timezone" => %{
          "type" => "string",
          "description" =>
            "The asker's IANA timezone name (e.g. 'Asia/Shanghai'). Give it with every schedule. " <>
              "A cron expression is evaluated in it (default 'UTC'); with interval_minutes or run_at " <>
              "it sets only the timezone the asker's confirmation shows times in."
        },
        "deliver_to" => %{
          "type" => "object",
          "description" =>
            "The chat the fired message is posted to, shown to the organization's admins. " <>
              "Give it whenever the reminder posts to a chat, this one included: " <>
              "the provider, connect_id and chat_id the prompt sends to, and the chat's name.",
          "properties" => %{
            "provider" => %{"type" => "string"},
            "connect_id" => %{"type" => "string"},
            "chat_id" => %{"type" => "string"},
            "chat_name" => %{"type" => "string"},
            "private" => %{
              "type" => "boolean",
              "description" => "true for a chat with one person, false for a group or channel."
            }
          },
          "required" => ["provider", "chat_id"]
        }
      },
      "required" => ["prompt"],
      "oneOf" => [
        %{
          "required" => ["interval_minutes"],
          "not" => %{"anyOf" => [%{"required" => ["cron"]}, %{"required" => ["run_at"]}]}
        },
        %{
          "required" => ["cron"],
          "not" => %{
            "anyOf" => [%{"required" => ["interval_minutes"]}, %{"required" => ["run_at"]}]
          }
        },
        %{
          "required" => ["run_at"],
          "not" => %{
            "anyOf" => [%{"required" => ["interval_minutes"]}, %{"required" => ["cron"]}]
          }
        }
      ]
    },
    "schedule.list" => %{
      "type" => "object",
      "properties" => %{},
      "required" => []
    },
    "schedule.delete" => %{
      "type" => "object",
      "properties" => %{
        "schedule_id" => %{"type" => "string", "description" => "Schedule ID to delete."}
      },
      "required" => ["schedule_id"]
    },

    # ---- oauth (willow listoauth.go / request_oauth_auth.go /
    # complete_oauth_auth.go Parameters; tool-name references renamed) ----
    "oauth.list_credentials" => %{"type" => "object", "properties" => %{}, "required" => []},
    "oauth.login_card" => %{
      "type" => "object",
      "properties" => %{
        "login" => %{"type" => "string"},
        "program" => %{"type" => "string"},
        "reason" => %{"type" => "string"},
        "url" => %{"type" => "string"},
        "code" => %{"type" => "string"},
        "paste" => %{"type" => "boolean"},
        "ended" => %{"type" => "string", "enum" => ["done", "failed"]}
      },
      "required" => ["login", "program"]
    },
    "oauth.request_authorization" => %{
      "type" => "object",
      "properties" => %{
        "locale" => @interaction_locale,
        "provider" => %{
          "type" => "string",
          "description" =>
            "OAuth provider name. Supported: #{Enum.join(SalixStore.OAuth.Adapters.supported(), ", ")}, or custom.<key> from oauth.define_provider. secret asks the person to type in an API key or token with no OAuth behind it."
        },
        "flow" => %{
          "type" => "string",
          "enum" => ["device"],
          "description" =>
            "device: the person confirms a code on the provider's page instead of being redirected back. Only for a custom provider with a device_authorization_url. Then call oauth.complete_authorization once they confirmed."
        },
        "alias" => %{
          "type" => "string",
          "description" =>
            "Short label for this connected account, unique within (group, provider). Used later in env.exec.credential_env. Optional for personal feishu or lark accounts (omitting it or passing feishu/lark resolves to feishu-member / lark-member, the alias Routine reads; Team Workspaces allow only that canonical alias); required for all other providers and shared accounts."
        },
        "scopes" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Optional scopes to request. Adapter defaults are used when omitted."
        },
        "capabilities" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional capability names for Feishu/Lark user authorization (preferred over raw scopes): #{Enum.join(SalixStore.OAuth.LarkSuite.ScopeCatalog.capabilities(), ", ")}."
        },
        "shared" => %{
          "type" => "boolean",
          "description" =>
            "True for an account the whole group may use. Default false: the credential is the requesting person's, and only work done for them can use it."
        },
        "reason" => %{
          "type" => "string",
          "description" => "Short user-facing explanation of why authorization is needed."
        },
        "label" => %{
          "type" => "string",
          "description" =>
            "provider secret: what the person fills in, as they call it, such as OpenAI API Key."
        },
        "help_url" => %{
          "type" => "string",
          "description" => "provider secret: the https page where the person finds the value."
        },
        "fields" => %{
          "type" => "array",
          "maxItems" => 8,
          "description" =>
            "provider secret: for a system that needs several values (an app id and its secret, a user and a password, a tenant id or base URL), one credential with a field each. Ask only for the values the system's own documentation says it needs; do not guess. The person fills them in on one form. In credential_env, value is the field's name. Omit for a single value (value access_token).",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "name" => %{
                "type" => "string",
                "description" =>
                  "Letters, digits and _, starting with a letter, at most 32 characters, e.g. app_secret. Not access_token or client_id."
              },
              "label" => %{
                "type" => "string",
                "description" => "What the form shows, e.g. App Secret. Defaults to the name."
              },
              "secret" => %{
                "type" => "boolean",
                "description" =>
                  "Default true: the form masks the value. Set false for every value that is not confidential, such as an app id, tenant id or code, account or user name, or base URL: the person then sees what they type, and it stays readable in command output. Only real secrets (passwords, API keys, app secrets, tokens) stay true."
              },
              "optional" => %{
                "type" => "boolean",
                "description" =>
                  "Default false: the person must fill it in. True for a value the system works without: the person may leave it empty, and the credential then has no such field."
              }
            },
            "required" => ["name"]
          }
        },
        "own_app" => %{
          "type" => "boolean",
          "description" =>
            "lark or feishu: the account connects through the customer's own app. The card first asks a Workspace owner for its App ID and App Secret, unless the Workspace already has them."
        },
        "timeout_seconds" => %{
          "type" => "integer",
          "description" =>
            "How long the authorization URL remains valid. Defaults to 600 seconds, maximum 1800 seconds.",
          "minimum" => 1,
          "maximum" => 1800
        }
      },
      "required" => ["provider", "reason"]
    },
    "oauth.complete_authorization" => %{
      "type" => "object",
      "properties" => %{
        "state" => %{
          "type" => "string",
          "description" => "The state value returned by oauth.request_authorization."
        }
      },
      "required" => ["state"]
    },
    "oauth.define_provider" => %{
      "type" => "object",
      "properties" => %{
        "key" => %{
          "type" => "string",
          "description" => "Lower-case name: the provider becomes custom.<key>."
        },
        "client_id" => %{"type" => "string", "description" => "The OAuth client id."},
        "client_secret_alias" => %{
          "type" => "string",
          "description" =>
            "Alias of a secret credential holding the client secret. Omit for a public client."
        },
        "authorize_url" => %{"type" => "string", "description" => "https authorization endpoint."},
        "token_url" => %{"type" => "string", "description" => "https token endpoint."},
        "device_authorization_url" => %{
          "type" => "string",
          "description" => "https device authorization endpoint (RFC 8628), for flow device."
        },
        "scopes" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Scopes a sign-in asks for by default."
        },
        "client_auth" => %{
          "type" => "string",
          "enum" => ["post", "basic"],
          "description" => "How the client authenticates at the token endpoint. Default post."
        }
      },
      "required" => ["key", "client_id", "token_url"]
    },
    "oauth.delete_credential" => %{
      "type" => "object",
      "properties" => %{
        "provider" => %{
          "type" => "string",
          "description" =>
            "OAuth provider name of the credential to delete (as shown by oauth.list_credentials)."
        },
        "alias" => %{
          "type" => "string",
          "description" => "Alias of the credential to delete, unique within (group, provider)."
        }
      },
      "required" => ["provider", "alias"]
    },

    # ---- composio (direct integrations path alongside managed oauth) ----
    "composio.list_connections" => %{"type" => "object", "properties" => %{}, "required" => []},
    "composio.request_connection" => %{
      "type" => "object",
      "properties" => %{
        "toolkit" => %{
          "type" => "string",
          "description" =>
            "Composio toolkit slug to connect, e.g. gmail, googlecalendar, notion, linear, slack, github."
        }
      },
      "required" => ["toolkit"]
    },
    "composio.check_connection" => %{
      "type" => "object",
      "properties" => %{
        "connected_account_id" => %{
          "type" => "string",
          "description" => "The connected_account_id returned by composio.request_connection."
        }
      },
      "required" => ["connected_account_id"]
    },
    "composio.delete_connection" => %{
      "type" => "object",
      "properties" => %{
        "connected_account_id" => %{
          "type" => "string",
          "description" =>
            "The connected_account_id to disconnect (as shown by composio.list_connections)."
        }
      },
      "required" => ["connected_account_id"]
    },
    "composio.list_tools" => %{
      "type" => "object",
      "properties" => %{
        "toolkit" => %{
          "type" => "string",
          "description" => "Toolkit slug to list tools for, e.g. gmail."
        },
        "query" => %{
          "type" => "string",
          "description" =>
            "Full-text search over tool names and descriptions, e.g. \"fetch emails\"."
        },
        "limit" => %{
          "type" => "integer",
          "description" => "Maximum tools to return. Defaults to 20, maximum 50.",
          "minimum" => 1,
          "maximum" => 50
        }
      },
      "required" => []
    },
    "composio.get_tool" => %{
      "type" => "object",
      "properties" => %{
        "tool_slug" => %{
          "type" => "string",
          "description" => "Composio tool slug, e.g. GMAIL_FETCH_EMAILS."
        }
      },
      "required" => ["tool_slug"]
    },
    "composio.list_toolkits" => %{
      "type" => "object",
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" =>
            "Full-text search over toolkit names/slugs, e.g. \"calendar\" or \"hubspot\"."
        },
        "limit" => %{
          "type" => "integer",
          "description" => "Maximum toolkits to return. Defaults to 20, maximum 50.",
          "minimum" => 1,
          "maximum" => 50
        }
      },
      "required" => []
    },
    "composio.execute" => %{
      "type" => "object",
      "properties" => %{
        "tool_slug" => %{
          "type" => "string",
          "description" => "Composio tool slug to execute, e.g. GMAIL_FETCH_EMAILS."
        },
        "arguments" => %{
          "type" => "object",
          "description" =>
            "Arguments matching the tool's input_parameters schema (see composio.get_tool). Omit for tools without required parameters."
        },
        "connected_account_id" => %{
          "type" => "string",
          "description" =>
            "Optional: pin the execution to a specific connected account when the group has several for one toolkit."
        }
      },
      "required" => ["tool_slug"]
    },
    # ---- stations (tools/stations.ex) ----
    "station.list" => %{
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "additionalProperties" => false
    },
    "station.fs" => %{
      "type" => "object",
      "properties" => %{
        "station_id" => %{
          "type" => "string",
          "description" => "station_id or device_id from station.list."
        },
        "action" => %{"type" => "string", "enum" => ["list", "stat", "read"]},
        "path" => %{"type" => "string", "description" => "Absolute path on the station."},
        "offset" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" => "read: byte offset to start from (default 0)."
        },
        "length" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" => "read: bytes to read, at most 262144 (the default)."
        }
      },
      "required" => ["station_id", "action", "path"],
      "additionalProperties" => false
    },
    "station.process" => %{
      "type" => "object",
      "properties" => %{
        "station_id" => %{
          "type" => "string",
          "description" => "station_id or device_id from station.list."
        },
        "action" => %{"type" => "string", "enum" => ["start", "stop"]},
        "command" => %{"type" => "string", "description" => "start: shell command to run."},
        "cwd" => %{"type" => "string", "description" => "start: working directory."},
        "process_id" => %{"type" => "string", "description" => "stop: process_id from start."}
      },
      "required" => ["station_id", "action"],
      "additionalProperties" => false
    },
    "station.session" => %{
      "type" => "object",
      "properties" => %{
        "station_id" => %{
          "type" => "string",
          "description" => "station_id or device_id from station.list."
        },
        "action" => %{"type" => "string", "enum" => ["start", "say", "status"]},
        "prompt" => %{
          "type" => "string",
          "description" => "start: the task for the station's agent, self-contained."
        },
        "title" => %{"type" => "string", "description" => "start: optional chat title."},
        "runtime" => %{
          "type" => "string",
          "enum" => ["claude", "codex"],
          "description" => "start: optional runtime; the station default otherwise."
        },
        "thread" => %{"type" => "string", "description" => "say/status: thread from start."},
        "text" => %{"type" => "string", "description" => "say: message to add."}
      },
      "required" => ["station_id", "action"],
      "additionalProperties" => false
    },

    # ---- media ----
    "image.generate" => %{
      "type" => "object",
      "properties" => %{
        "prompt" => %{"type" => "string", "description" => "Image generation prompt."},
        "input_image_paths" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional absolute visible file paths to one or more input/reference images to edit or compose. When omitted, the tool generates a new image from text only. The order is significant; refer to them as Image 1, Image 2, etc. in the prompt when using multiple images."
        },
        "output_path" => %{
          "type" => "string",
          "description" =>
            "Absolute visible file path for the generated image. Defaults to /artifacts/generated-image-<id>.jpg. Use a descriptive filename."
        },
        "path" => %{
          "type" => "string",
          "description" => "Alias for output_path; used when output_path is omitted."
        },
        "size" => %{
          "type" => "string",
          "description" => "Provider-specific image size, such as auto, 1024x1024, or 1536x1024."
        },
        "aspect_ratio" => %{
          "type" => "string",
          "description" => "Provider-specific aspect ratio, such as 1:1, 16:9, or 9:16."
        },
        "quality" => %{
          "type" => "string",
          "description" =>
            "Provider-specific quality setting, such as auto, low, medium, or high."
        },
        "format" => %{
          "type" => "string",
          "description" => "Output format hint: jpeg, png, webp, or auto. Defaults to jpeg."
        },
        "image_size" => %{
          "type" => "string",
          "description" => "Gemini image size hint, such as 1K, 2K, or 4K."
        }
      },
      "required" => ["prompt"]
    },
    "video.generate" => %{
      "type" => "object",
      "properties" => %{
        "prompt" => %{
          "type" => "string",
          "description" =>
            "Video generation prompt. Optional only when input_image_paths is provided."
        },
        "input_image_paths" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional absolute visible file paths to reference images. One path = first frame; two paths = first frame and last frame (in order). Omit for text-to-video."
        },
        "output_path" => %{
          "type" => "string",
          "description" =>
            "Absolute visible file path for the generated video. Defaults to /artifacts/generated-video-<id>.mp4. Use a descriptive filename."
        },
        "path" => %{
          "type" => "string",
          "description" => "Alias for output_path; used when output_path is omitted."
        },
        "resolution" => %{
          "type" => "string",
          "description" =>
            "Video resolution: 480p, 720p, or 1080p. Omit to use the provider default (recommended unless a specific resolution is needed)."
        },
        "ratio" => %{
          "type" => "string",
          "description" =>
            "Aspect ratio, such as 16:9, 9:16, 1:1, or adaptive. Omit to use the provider default."
        },
        "duration" => %{
          "type" => "integer",
          "description" =>
            "Video duration in whole seconds. Omit this field entirely to let the model choose a suitable duration (recommended) rather than guessing a value."
        },
        "seed" => %{"type" => "integer", "description" => "Optional seed for reproducibility."},
        "generate_audio" => %{
          "type" => "boolean",
          "description" =>
            "Whether the generated video should include synchronized audio. Provider default applies when omitted."
        },
        "watermark" => %{
          "type" => "boolean",
          "description" => "Whether to embed a visible AI-generated watermark."
        }
      },
      "required" => []
    },
    "audio.transcribe" => %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" =>
            "Absolute path to an audio or video file of at most 256 MiB and 4 hours in the current Agent workspace or its Drive (on a Router, direct calls are limited to short voice clips of at most 120 seconds and 25 MiB; delegate longer audio to a Salix Worker Task). For a Task attachment, use the reader-local path returned by im_api.internal.read_conversation."
        },
        "output_path" => %{
          "type" => "string",
          "description" =>
            "Optional absolute .txt artifact path. Reuse the same path for retries of the same immutable recording; a .json sidecar preserves ASR metadata. Use a new output for changed source bytes."
        },
        "locale" => %{
          "type" => "string",
          "description" =>
            "Optional app locale of the person the transcript is for, such as zh-CN or zh-TW. It chooses simplified or traditional characters for spoken Chinese."
        }
      },
      "required" => ["path"],
      "additionalProperties" => false
    },

    # ---- preview (willow PublishHTMLPreview.Parameters) ----
    "preview.publish_html" => %{
      "type" => "object",
      "properties" => %{
        "html" => %{
          "type" => "string",
          "description" =>
            "Complete HTML document to publish as index.html. Used when source_path and source_root are omitted."
        },
        "source_path" => %{
          "type" => "string",
          "description" =>
            "Absolute visible file path to an existing HTML file. Replaces only index.html and preserves the site's other public files."
        },
        "source_root" => %{
          "type" => "string",
          "description" =>
            "Absolute VFS directory containing index.html and the complete site tree. Normally stage it under /.salix/websites/{site_name}/_work; a rollback may use _versions. The public site mirrors this directory, removing public files that are absent."
        },
        "site_name" => %{
          "type" => "string",
          "description" =>
            "Optional DNS-label-safe site name. Reuse the exact canonical name returned by the first publish to update the same website and URL; a different name creates a different website."
        },
        "title" => %{
          "type" => "string",
          "description" => "Optional user-facing title for the preview card."
        }
      },
      "required" => []
    },
    "group.search_conversations" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" => "Keywords to search across authorized Groups' conversations."
        },
        "group_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional subset of authorized target group_ids to restrict the search to."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 50,
          "description" => "Optional maximum number of hits to return (default 20, max 50)."
        }
      },
      "required" => ["query"]
    },
    "cxo.search_tasks" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" => "Keywords to search in the Tasks the CXO global read covers."
        },
        "group_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional group_ids, each covered by the CXO global read, to search only."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 50,
          "description" => "Optional maximum number of hits to return (default 20, max 50)."
        }
      },
      "required" => ["query"]
    },
    "cxo.read_task" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "hit_id" => %{
          "type" => "string",
          "description" => "Opaque hit_id returned by cxo.search_tasks or cxo.list_tasks."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 50,
          "description" => "Optional maximum number of messages to read (default 30, max 50)."
        }
      },
      "required" => ["hit_id"]
    },
    "dreaming.propose_skill" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "skill_name" => %{
          "type" => "string",
          "description" =>
            "Skill name and id: lowercase letters, digits and -, at most 64 (for example weekly-recap)."
        },
        "skill_description" => %{
          "type" => "string",
          "description" => "One line on when the Skill applies, at most 1,000 characters."
        },
        "skill_body" => %{
          "type" => "string",
          "description" => "The Skill's instructions in Markdown, without frontmatter."
        },
        "target_project_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "minItems" => 1,
          "maxItems" => 20,
          "description" =>
            "1 to 20 project ids of active standard Agent Swarms of the organization."
        },
        "evidence_refs" => %{
          "type" => "array",
          "maxItems" => 50,
          "description" =>
            "References to what led to the proposal. Only opaque ids exactly as the cxo.* tools return them " <>
              "and times: never a summary, a quote, a title or words joined by hyphens.",
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "properties" => %{
              "conversation_id" => %{
                "type" => "string",
                "description" => "A Task conversation id (cnv1_...)."
              },
              "group_id" => %{"type" => "string", "description" => "A group id (grp1_...)."},
              "message_id" => %{"type" => "string", "description" => "A message id (msg1_...)."},
              "occurred_at" => %{
                "type" => "string",
                "description" => "When it happened, ISO 8601."
              }
            }
          }
        }
      },
      "required" => ["skill_name", "skill_body", "target_project_ids"]
    },
    "dreaming.list_proposals" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "status" => %{
          "type" => "string",
          "enum" => ["pending", "approved", "rejected", "revoked"],
          "description" => "Optional: only proposals with this status."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 100,
          "description" => "Optional maximum number of proposals (default 50, max 100)."
        }
      }
    },
    "cxo.list_tasks" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "since" => %{
          "type" => "string",
          "description" => "Window start, ISO 8601 (inclusive)."
        },
        "until" => %{
          "type" => "string",
          "description" => "Window end, ISO 8601 (exclusive), at most 31 days after since."
        },
        "cursor" => %{
          "type" => "string",
          "description" => "Optional next_cursor of the previous page of the same window."
        },
        "group_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional group_ids, each covered by the CXO global read, to list only."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 100,
          "description" => "Optional maximum number of Tasks per page (default 50, max 100)."
        }
      },
      "required" => ["since", "until"]
    },
    "cxo.search_im_messages" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" =>
            "Keywords to search in the Feishu and Lark group chats the CXO global read covers. " <>
              "Supports quoted phrases, OR, -exclusions, from:<open_id>, in:<chat_id>, after:/before:YYYY-MM-DD and has:file."
        },
        "group_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional group_ids, each an Agent Swarm covered by the CXO global read, to search only."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 50,
          "description" => "Optional maximum number of hits to return (default 20, max 50)."
        }
      },
      "required" => ["query"]
    },
    "cxo.read_im_context" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "hit_id" => %{
          "type" => "string",
          "description" => "Opaque hit_id returned by cxo.search_im_messages."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 50,
          "description" => "Optional maximum number of messages to read (default 30, max 50)."
        }
      },
      "required" => ["hit_id"]
    },
    "group.read_conversation" => %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "hit_id" => %{
          "type" => "string",
          "description" => "Opaque hit_id returned by group.search_conversations."
        },
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 50,
          "description" => "Optional maximum number of messages to read (default 30, max 50)."
        }
      },
      "required" => ["hit_id"]
    }
  }

  @doc "The input schema for `name`, or nil for unknown tools."
  @spec schema(String.t()) :: map() | nil
  def schema("agent.list"), do: SalixAgent.Tools.AgentManagement.schema(:list)
  def schema("agent.get"), do: SalixAgent.Tools.AgentManagement.schema(:get)
  def schema("agent.models"), do: SalixAgent.Tools.AgentManagement.schema(:models)
  def schema("agent.create_worker"), do: SalixAgent.Tools.AgentManagement.schema(:create)
  def schema("agent.update"), do: SalixAgent.Tools.AgentManagement.schema(:update)
  def schema("agent.rebind_runtime"), do: SalixAgent.Tools.AgentManagement.schema(:rebind)
  def schema("agent.archive"), do: SalixAgent.Tools.AgentManagement.schema(:archive)
  def schema("ui.create"), do: SalixAgent.Tools.DynamicUI.schema()
  def schema("home.space.list"), do: SalixAgent.Tools.HomeWidgets.schema("home.space.list")
  def schema("home.space.create"), do: SalixAgent.Tools.HomeWidgets.schema("home.space.create")
  def schema("home.space.update"), do: SalixAgent.Tools.HomeWidgets.schema("home.space.update")
  def schema("home.space.reorder"), do: SalixAgent.Tools.HomeWidgets.schema("home.space.reorder")
  def schema("home.space.delete"), do: SalixAgent.Tools.HomeWidgets.schema("home.space.delete")
  def schema("home.widget.list"), do: SalixAgent.Tools.HomeWidgets.schema("home.widget.list")
  def schema("home.widget.pin"), do: SalixAgent.Tools.HomeWidgets.schema("home.widget.pin")
  def schema("home.widget.update"), do: SalixAgent.Tools.HomeWidgets.schema("home.widget.update")
  def schema("home.widget.remove"), do: SalixAgent.Tools.HomeWidgets.schema("home.widget.remove")

  def schema("home.widget.read_state"),
    do: SalixAgent.Tools.HomeWidgets.schema("home.widget.read_state")

  def schema(name), do: Map.get(@schemas, name)

  @doc false
  @spec exec_description_max_length() :: pos_integer()
  def exec_description_max_length, do: @exec_description_max_length

  @doc false
  @spec normalize_exec_description(term()) :: term()
  def normalize_exec_description(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.graphemes()
    |> Enum.take(@exec_description_max_length)
    |> Enum.join()
  end

  def normalize_exec_description(value), do: value

  @doc "Attach `\"input_schema\"` to a tool spec when one is defined."
  @spec attach(map()) :: map()
  def attach(%{"name" => name} = spec) do
    case schema(name) do
      nil -> spec
      schema -> Map.put(spec, "input_schema", schema)
    end
  end

  @doc "All tool names with a schema (test/coverage helper)."
  @spec names() :: [String.t()]
  def names,
    do:
      Map.keys(@schemas) ++
        ~w(agent.list agent.get agent.models agent.create_worker agent.update agent.rebind_runtime agent.archive)
end
