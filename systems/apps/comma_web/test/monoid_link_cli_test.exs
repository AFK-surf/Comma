defmodule CommaWeb.MonoidLink.CLITest do
  use SystemsClock.Case, async: false

  require SystemsRuntime.Proc
  alias CommaWeb.MonoidLink.CLI

  @valid_ref "1.AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE"
  @zero_ref "1.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
  @valid_invite "mlk3_super_secret_invite_token_value_12345"

  test "validate_server_url enforces allowlist and blocks SSRF shapes" do
    assert {:ok, "https://link.monoid.build"} = CLI.validate_server_url(nil)
    assert {:ok, "https://link.monoid.build"} = CLI.validate_server_url("")

    assert {:ok, "https://link.monoid.build"} =
             CLI.validate_server_url("https://link.monoid.build/")

    assert {:ok, "https://monoid.link"} = CLI.validate_server_url("https://MONOID.LINK:443")

    assert {:error, :invalid_server_url} = CLI.validate_server_url("https://evil.example")
    assert {:error, :invalid_server_url} = CLI.validate_server_url("http://link.monoid.build")
    assert {:error, :invalid_server_url} = CLI.validate_server_url("http://169.254.169.254")

    assert {:error, :invalid_server_url} =
             CLI.validate_server_url("https://user:pass@link.monoid.build")

    assert {:error, :invalid_server_url} =
             CLI.validate_server_url("https://link.monoid.build/extra")

    assert {:error, :invalid_server_url} =
             CLI.validate_server_url("https://link.monoid.build?a=1")

    assert {:error, :invalid_server_url} =
             CLI.validate_server_url("https://link.monoid.build#frag")

    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_allowed_servers, [
      "http://127.0.0.1:8787"
    ])

    assert {:ok, "http://127.0.0.1:8787"} = CLI.validate_server_url("http://127.0.0.1:8787")
    assert {:error, :invalid_server_url} = CLI.validate_server_url("http://127.0.0.1:9999")
  end

  test "validates invite, room_number (6..16), non-zero ref, bot_name, and suggested_name" do
    assert {:ok, "mlk1_abc"} = CLI.validate_invite("mlk1_abc")
    assert {:ok, "mlk2_def"} = CLI.validate_invite("mlk2_def")
    assert {:ok, @valid_invite} = CLI.validate_invite(@valid_invite)

    assert {:error, :invalid_invite} = CLI.validate_invite("bad_prefix_123")
    assert {:error, :invalid_invite} = CLI.validate_invite("mlk3_")
    assert {:error, :invalid_invite} = CLI.validate_invite("mlk3_has space")
    assert {:error, :invalid_invite} = CLI.validate_invite("mlk3_has\nnewline")

    assert {:error, :invalid_invite} =
             CLI.validate_invite("mlk3_" <> String.duplicate("a", 4_096))

    # Real room.pion format: lowercase alnum excluding i/l/o/u, length 6..16.
    assert {:ok, "dfrtz8"} = CLI.validate_room_number("dfrtz8")
    assert {:ok, "1234567890abcdef"} = CLI.validate_room_number("1234567890abcdef")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("a1b2c")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("1234567890abcdefg")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("a1b2ci")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("a1b2cl")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("a1b2co")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("a1b2cu")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("A1B2C3")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("room_1")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("room-1")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("-flag")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("../room")
    assert {:error, :invalid_room_number} = CLI.validate_room_number("dfrtz8\n")

    # ref: seq in 1..INT64_MAX, canonical non-zero 32-byte base64url hash.
    assert {:ok, @valid_ref} = CLI.validate_ref(@valid_ref)
    assert {:ok, @valid_ref} = CLI.validate_ref("u" <> @valid_ref)
    assert {:error, :invalid_ref} = CLI.validate_ref(@zero_ref)
    assert {:error, :invalid_ref} = CLI.validate_ref(@valid_ref <> "\n")

    assert {:error, :invalid_ref} =
             CLI.validate_ref("0.AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE")

    assert {:error, :invalid_ref} =
             CLI.validate_ref("9223372036854775808.AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE")

    # Non-canonical trailing bits (last char 'F' vs canonical 'E' for 32x 0x01).
    assert {:error, :invalid_ref} =
             CLI.validate_ref("1.AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQF")

    assert {:error, :invalid_ref} = CLI.validate_ref("1.short")
    assert CLI.default_leave_timeout_ms() == 12_000
    assert {:error, :invalid_ref} = CLI.validate_ref("not-a-ref")

    assert {:ok, "Comma"} = CLI.validate_bot_name(nil)
    assert {:ok, "Comma"} = CLI.validate_bot_name("   ")
    assert {:ok, "Helper Bot"} = CLI.validate_bot_name("  Helper Bot  ")
    assert {:error, :invalid_bot_name} = CLI.validate_bot_name(String.duplicate("x", 33))
    assert {:error, :invalid_bot_name} = CLI.validate_bot_name("bad\nname")
    assert {:error, :invalid_bot_name} = CLI.validate_bot_name("-flag")
    assert {:error, :invalid_bot_name} = CLI.validate_bot_name("mlk3_secret")
    assert {:error, :invalid_bot_name} = CLI.validate_bot_name("mlk1_secret")

    assert {:ok, "notes.txt"} = CLI.validate_suggested_name("notes.txt")
    assert {:error, :invalid_suggested_name} = CLI.validate_suggested_name("../notes.txt")
    assert {:error, :invalid_suggested_name} = CLI.validate_suggested_name("dir/notes.txt")
    assert {:error, :invalid_suggested_name} = CLI.validate_suggested_name("dir\\notes.txt")
    assert {:error, :invalid_suggested_name} = CLI.validate_suggested_name("a.b.txt")
    assert {:error, :invalid_suggested_name} = CLI.validate_suggested_name("notes.sh")
    assert {:error, :invalid_suggested_name} = CLI.validate_suggested_name("notes.txt\n")

    # Desktop filename rules aligned with link_core computer.pion:98-117.
    max_255 = String.duplicate("a", 251) <> ".txt"
    over_256 = String.duplicate("a", 252) <> ".txt"

    for valid <- ["记录.txt", "甲.txt", "Notes.txt", "My Notes.txt", "notes-1_a.txt", max_255] do
      assert {:ok, ^valid} = CLI.validate_desktop_name(valid)
    end

    for invalid <- [
          ".txt",
          "NOTES.TXT",
          "CON.txt",
          "con.txt",
          "prn.txt",
          "aux.txt",
          "nul.txt",
          "conin$.txt",
          "conout$.txt",
          "clock$.txt",
          "com1.txt",
          "COM9.txt",
          "lpt².txt",
          "a/b.txt",
          "a\\b.txt",
          "-bad.txt",
          "bad .txt",
          " bad.txt",
          "a.b.txt",
          "a．b.txt",
          "a。b.txt",
          "a／b.txt",
          "a＼b.txt",
          "a<b.txt",
          "a:b.txt",
          "a\"b.txt",
          "a|b.txt",
          "a?b.txt",
          "a*b.txt",
          "a\u200Bb.txt",
          "a\u202Eb.txt",
          "notes.sh",
          "notes.txt\n",
          over_256
        ] do
      assert {:error, :invalid_name} = CLI.validate_desktop_name(invalid),
             "expected invalid desktop name: #{inspect(invalid)}"
    end

    # Desktop program purpose rules (single-line <= 80 chars, no quotes/newlines/leading dash).
    purpose_80 = String.duplicate("a", 80)
    assert {:ok, "Check disk space"} = CLI.validate_purpose("  Check disk space  ")
    assert {:ok, ^purpose_80} = CLI.validate_purpose(purpose_80)
    assert {:error, :invalid_purpose} = CLI.validate_purpose("")
    assert {:error, :invalid_purpose} = CLI.validate_purpose("   ")
    assert {:error, :invalid_purpose} = CLI.validate_purpose(String.duplicate("a", 81))
    assert {:error, :invalid_purpose} = CLI.validate_purpose("bad\nline")
    assert {:error, :invalid_purpose} = CLI.validate_purpose("bad\rline")
    assert {:error, :invalid_purpose} = CLI.validate_purpose(~s(has "double" quote))
    assert {:error, :invalid_purpose} = CLI.validate_purpose("has 'single' quote")
    assert {:error, :invalid_purpose} = CLI.validate_purpose("-flag")
  end

  test "build_args supports v0.1.41 desktop actions via stdin and preserves legacy terminal/text actions" do
    server = "https://link.monoid.build"
    home = "/tmp/mlk-home"
    room = "dfrtz8"

    {:ok, join_args, join_stdin} =
      CLI.build_args(:join, server, home, %{
        invite: @valid_invite,
        bot_name: "Comma",
        wait_admit_sec: 5
      })

    assert join_args == [
             "--home",
             home,
             "--server",
             server,
             "--json",
             "room",
             "join",
             "--name",
             "Comma",
             "--wait-admit",
             "5"
           ]

    refute Enum.any?(join_args, &String.contains?(&1, @valid_invite))
    assert join_stdin == @valid_invite <> "\n"

    # Real v0.1.40 computer actions.
    assert {:ok, term_args, "echo secret\n"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "terminal", "input" => "echo secret\n"}
             })

    assert Enum.take(term_args, -2) == ["terminal", "-"]
    refute Enum.any?(term_args, &String.contains?(&1, "echo secret"))

    for {act, expected} <- [
          {"screen", "screen"},
          {"terminal_screen", "screen"},
          {"enter", "enter"},
          {"interrupt", "interrupt"},
          {"terminal_interrupt", "interrupt"},
          {"read", "read"},
          {"read_text", "read"}
        ] do
      assert {:ok, args, nil} =
               CLI.build_args(:computer, server, home, %{
                 room_number: room,
                 ref: @valid_ref,
                 action_spec: %{"action" => act}
               })

      assert List.last(args) == expected
    end

    assert {:ok, save_args, "body"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "save_text",
                 "suggested_name" => "draft.txt",
                 "content" => "body"
               }
             })

    assert Enum.take(save_args, -3) == ["save", "draft.txt", "-"]

    assert {:ok, copy_args, "body"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "copy_text", "content" => "body"}
             })

    assert Enum.take(copy_args, -2) == ["copy", "-"]

    # Desktop v0.1.41 actions (payloads always via stdin "-", never in argv).
    assert {:ok, list_args, nil} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "list"}
             })

    assert list_args == [
             "--home",
             home,
             "--server",
             server,
             "--json",
             "computer",
             room,
             @valid_ref,
             "list"
           ]

    assert {:ok, desktop_read_args, nil} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "read", "name" => "记录.txt"}
             })

    assert Enum.take(desktop_read_args, -2) == ["read", "记录.txt"]

    assert {:ok, desktop_space_args, "hi"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "create", "name" => "My Notes.txt", "text" => "hi"}
             })

    assert Enum.take(desktop_space_args, -3) == ["create", "My Notes.txt", "-"]

    assert {:error, :invalid_name} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "read", "name" => "NOTES.TXT"}
             })

    assert {:ok, create_args, "-dash-prefix body"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "create",
                 "name" => "notes.txt",
                 "text" => "-dash-prefix body"
               }
             })

    assert Enum.take(create_args, -3) == ["create", "notes.txt", "-"]
    refute Enum.any?(create_args, &String.contains?(&1, "-dash-prefix"))

    assert {:error, :invalid_text} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "create", "name" => "notes.txt", "text" => ""}
             })

    assert {:error, :invalid_text} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "append",
                 "name" => "notes.txt",
                 "text" => String.duplicate("a", 16_385)
               }
             })

    assert {:ok, append_args, "more\n"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "append", "name" => "notes.txt", "text" => "more\n"}
             })

    assert Enum.take(append_args, -3) == ["append", "notes.txt", "-"]

    # replace allows empty replacement text "" and checks combined byte size <= 16 KiB.
    assert {:ok, replace_args, replace_stdin} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "replace",
                 "name" => "notes.txt",
                 "old" => "-old",
                 "text" => ""
               }
             })

    assert Enum.take(replace_args, -3) == ["replace", "notes.txt", "-"]
    refute Enum.any?(replace_args, &String.contains?(&1, "-old"))
    assert %{"old" => "-old", "text" => ""} = Jason.decode!(replace_stdin)

    assert {:error, :invalid_replace} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "replace",
                 "name" => "notes.txt",
                 "old" => "same",
                 "text" => "same"
               }
             })

    assert {:error, :invalid_replace} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "replace",
                 "name" => "notes.txt",
                 "old" => "",
                 "text" => "new"
               }
             })

    assert {:error, :invalid_replace} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "replace",
                 "name" => "notes.txt",
                 "old" => String.duplicate("a", 10_000),
                 "text" => String.duplicate("b", 6_385)
               }
             })

    assert {:ok, program_args, "\n"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "program",
                 "purpose" => "Send enter",
                 "input" => "\n"
               }
             })

    assert Enum.take(program_args, -3) == ["program", "Send enter", "-"]

    assert {:ok, program_text_args, "-ls -la\n"} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "program",
                 "purpose" => "Run command",
                 "text" => "-ls -la\n"
               }
             })

    assert Enum.take(program_text_args, -3) == ["program", "Run command", "-"]
    refute Enum.any?(program_text_args, &String.contains?(&1, "-ls"))

    assert {:error, :invalid_input} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "program",
                 "purpose" => "Too big",
                 "text" => String.duplicate("x", 4_097)
               }
             })

    assert {:error, :invalid_input} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "program", "purpose" => "Empty", "text" => ""}
             })

    assert {:error, :invalid_purpose} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{
                 "action" => "program",
                 "purpose" => "bad \"quote\"",
                 "text" => "ls\n"
               }
             })

    assert {:error, :unsupported_action} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => "delete"}
             })

    assert {:error, :invalid_action} =
             CLI.build_args(:computer, server, home, %{
               room_number: room,
               ref: @valid_ref,
               action_spec: %{"action" => nil}
             })
  end

  test "normalize_offer, check_offer_action, and decode_wait_line preserve kind, shell, open, and yours" do
    desktop = %{
      "ref" => @valid_ref,
      "kind" => "desktop",
      "shell" => "zsh",
      "open" => false,
      "yours" => true,
      "expires_at_ms" => 9_999_999_999_999
    }

    assert {:ok, norm_desktop} = CLI.normalize_offer(desktop)
    assert norm_desktop.kind == "desktop"
    assert norm_desktop.shell == "zsh"
    assert norm_desktop.open == false
    assert norm_desktop.yours == true

    # Legacy terminal offer: shell without kind.
    assert {:ok, norm_term} = CLI.normalize_offer(%{"ref" => @valid_ref, "shell" => "powershell"})
    assert norm_term.kind == "terminal"
    assert norm_term.shell == "powershell"
    assert norm_term.yours == nil

    # Legacy text offer: no kind and no shell.
    assert {:ok, norm_text} = CLI.normalize_offer(%{"ref" => @valid_ref, "yours" => false})
    assert norm_text.kind == "text"
    assert norm_text.shell == nil
    assert norm_text.yours == false

    # Mode gating.
    assert :ok = CLI.check_offer_action(norm_desktop, %{"action" => "list"})
    assert :ok = CLI.check_offer_action(norm_desktop, %{"action" => "read", "name" => "a.txt"})
    assert {:error, :invalid_name} = CLI.check_offer_action(norm_desktop, %{"action" => "read"})

    assert {:error, :terminal_not_open} =
             CLI.check_offer_action(norm_desktop, %{"action" => "screen"})

    assert {:error, :terminal_not_open} =
             CLI.check_offer_action(norm_desktop, %{"action" => "interrupt"})

    assert :ok =
             CLI.check_offer_action(%{norm_desktop | open: true}, %{"action" => "screen"})

    assert :ok =
             CLI.check_offer_action(%{norm_desktop | open: true}, %{"action" => "interrupt"})

    assert {:error, :unsupported_action} =
             CLI.check_offer_action(norm_desktop, %{"action" => "terminal"})

    assert {:error, :unsupported_action} =
             CLI.check_offer_action(norm_desktop, %{"action" => "save"})

    assert :ok = CLI.check_offer_action(norm_term, %{"action" => "terminal"})
    assert :ok = CLI.check_offer_action(norm_term, %{"action" => "screen"})

    assert {:error, :unsupported_action} =
             CLI.check_offer_action(norm_term, %{"action" => "program"})

    assert :ok = CLI.check_offer_action(norm_text, %{"action" => "read"})
    assert :ok = CLI.check_offer_action(norm_text, %{"action" => "save"})

    assert {:error, :invalid_action} =
             CLI.check_offer_action(norm_text, %{"action" => "read", "name" => "a.txt"})

    assert {:error, :unsupported_action} =
             CLI.check_offer_action(norm_text, %{"action" => "list"})

    # decode_wait_line normalizes sig_verified: true offers and pulls speaker.yours,
    # while leaving unverified frames untouched.
    line =
      Jason.encode!(%{
        "ok" => true,
        "messages" => [
          %{
            "sig_verified" => true,
            "speaker" => %{"who" => "peer", "yours" => false},
            "computer" => %{
              "type" => "offer",
              "ref" => @valid_ref,
              "kind" => "desktop",
              "shell" => "zsh"
            }
          },
          %{
            "sig_verified" => false,
            "speaker" => %{"who" => "forger", "yours" => true},
            "computer" => %{
              "type" => "offer",
              "ref" => @valid_ref,
              "shell" => "powershell"
            }
          }
        ]
      })

    assert {:ok, %{"messages" => [verified, unverified]}} = CLI.decode_wait_line(line)
    assert verified["computer"]["kind"] == "desktop"
    assert verified["computer"]["shell"] == "zsh"
    assert verified["computer"]["yours"] == false
    assert verified["computer"]["sender"] == "peer"
    refute Map.has_key?(unverified["computer"], "kind")
    refute Map.has_key?(unverified["computer"], "yours")
  end

  test "real port execution unlinks 0600 stdin file before exec and preserves outcome_unknown request_id" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "mlk-cli-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)
    on_exit(fn -> File.rm_rf!(tmp) end)

    stub = Path.join(tmp, "monoid-link-stub")

    File.write!(stub, """
    #!/bin/sh
    argv="$*"
    stdin_data="$(cat)"
    leftover="$(ls -A "$2" 2>/dev/null | grep -c '^\\.stdin-' || true)"
    printf '{"argv_has_secret":%s,"stdin_len":%d,"leftover_stdin":%d,"room_number":"dfrtz8","storage":"%s"}\\n' \
      "$(printf '%s' "$argv" | grep -q 'mlk3_super_secret' && echo true || echo false)" \
      "${#stdin_data}" \
      "$leftover" \
      "$MONOID_LINK_STORAGE"
    """)

    File.chmod!(stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, stub)

    assert {:ok,
            %{
              "argv_has_secret" => false,
              "stdin_len" => len,
              "leftover_stdin" => 0,
              "storage" => "file"
            }} =
             CLI.join("https://link.monoid.build", tmp, @valid_invite, "Comma")

    assert len == byte_size(@valid_invite)

    assert {:ok, %{"ok" => true, "computers" => [comp]}} =
             status_with_stub(tmp, """
             #!/bin/sh
             printf '{"ok":true,"computers":[{"ref":"#{@valid_ref}","kind":"desktop","shell":"zsh","open":false,"yours":false,"expires_at_ms":9999999999999}]}\\n'
             """)

    assert comp["kind"] == "desktop"
    assert comp["shell"] == "zsh"
    assert comp["open"] == false
    assert comp["yours"] == false

    # Desktop replace sends JSON via stdin with zero payload in argv.
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, stub)

    assert {:ok, %{"argv_has_secret" => false, "stdin_len" => rep_len, "leftover_stdin" => 0}} =
             CLI.computer("https://link.monoid.build", tmp, "dfrtz8", @valid_ref, %{
               "action" => "replace",
               "name" => "notes.txt",
               "old" => "mlk3_super_secret",
               "text" => ""
             })

    assert rep_len == byte_size(Jason.encode!(%{"old" => "mlk3_super_secret", "text" => ""}))

    # Non-zero exit JSON preserves request_id for outcome_unknown guidance.
    err_stub = Path.join(tmp, "monoid-link-err-stub")

    File.write!(err_stub, """
    #!/bin/sh
    printf '{"code":"outcome_unknown","request_id":"req-unsure-99"}\\n'
    exit 1
    """)

    File.chmod!(err_stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, err_stub)

    assert {:error, {:cli_error, "outcome_unknown", 1, "req-unsure-99"}} =
             CLI.computer("https://link.monoid.build", tmp, "dfrtz8", @valid_ref, %{
               "action" => "terminal",
               "input" => "ls\n"
             })

    # leave maps already_running -> :timeout (504) and ok:false / other errors -> :leave_failed (502).
    busy_stub = Path.join(tmp, "monoid-link-busy-stub")

    File.write!(busy_stub, """
    #!/bin/sh
    printf '{"ok":false,"code":"already_running"}\\n'
    exit 1
    """)

    File.chmod!(busy_stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, busy_stub)
    assert {:error, :timeout} = CLI.leave("https://link.monoid.build", tmp, "dfrtz8")

    fail_stub = Path.join(tmp, "monoid-link-fail-stub")

    File.write!(fail_stub, """
    #!/bin/sh
    printf '{"ok":false,"code":"server_error"}\\n'
    exit 0
    """)

    File.chmod!(fail_stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, fail_stub)
    assert {:error, :leave_failed} = CLI.leave("https://link.monoid.build", tmp, "dfrtz8")
  end

  test "pinned real monoid-link v0.1.43 binary parses --name, --wait-admit, room_number bounds, meeting-ticket, and desktop actions" do
    bin =
      System.get_env("MONOID_LINK_BIN") ||
        case :code.priv_dir(:comma_web) do
          {:error, _} -> nil
          dir -> Path.join(to_string(dir), "monoid-link")
        end

    if is_binary(bin) and File.regular?(bin) do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "mlk-real-bin-#{SystemsRuntime.Proc.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp)
      File.chmod!(tmp, 0o700)
      on_exit(fn -> File.rm_rf!(tmp) end)
      SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, bin)

      # Must reach token validation (NOT usage error on --name / --wait-admit).
      assert {:error, {:cli_error, "invalid_token", _, nil}} =
               CLI.join("https://link.monoid.build", tmp, "mlk3_invalid", "Comma",
                 wait_admit_sec: 5
               )

      # Valid 6-char and 16-char room numbers and v0.1.43 desktop actions + meeting-ticket reach unknown_room (NOT invalid_args).
      assert {:error, {:cli_error, "unknown_room", _, nil}} =
               CLI.meeting_ticket("https://link.monoid.build", tmp, "1234567890abcdef",
                 name: "Comma"
               )

      for spec <- [
            %{"action" => "screen"},
            %{"action" => "list"},
            %{"action" => "read", "name" => "notes.txt"},
            %{"action" => "create", "name" => "notes.txt", "text" => "hello"},
            %{"action" => "append", "name" => "notes.txt", "text" => "world"},
            %{"action" => "replace", "name" => "notes.txt", "old" => "hello", "text" => "hi"},
            %{"action" => "program", "purpose" => "Check version", "text" => "echo ok\n"}
          ] do
        assert {:error, {:cli_error, "unknown_room", _, nil}} =
                 CLI.computer(
                   "https://link.monoid.build",
                   tmp,
                   "1234567890abcdef",
                   @valid_ref,
                   spec
                 )
      end
    end
  end

  test "fetch.sh has valid syntax and SHA256SUMS covers all four supported platforms" do
    repo_root = Path.expand("../../../../", __DIR__)
    fetch_sh = Path.join(repo_root, "systems/native/monoid-link/fetch.sh")
    sums_path = Path.join(repo_root, "systems/native/monoid-link/SHA256SUMS")
    version_path = Path.join(repo_root, "systems/native/monoid-link/MONOID_LINK_VERSION")

    assert File.regular?(fetch_sh)
    assert String.trim(File.read!(version_path)) == "monoid-link-cli-v0.1.43"

    {_, 0} = System.cmd("bash", ["-n", fetch_sh])

    assets =
      sums_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        [hash, asset] = String.split(line, ~r/\s+/, parts: 2)
        {asset, hash}
      end)

    for asset <-
          ~w(monoid-link-darwin-arm64 monoid-link-darwin-x64 monoid-link-linux-arm64 monoid-link-linux-x64) do
      assert Map.has_key?(assets, asset)
      assert String.length(assets[asset]) == 64
    end
  end

  test "decode_wait_line and history preserve valid meeting events (including empty text transcript) and drop malformed ones" do
    line =
      Jason.encode!(%{
        "ok" => true,
        "messages" => [
          %{
            "text" => "",
            "client_msg_id" => "cm-1",
            "meeting" => %{
              "kind" => "transcript",
              "call_id" => "call-1",
              "seq" => 1,
              "start_ms" => 1_000,
              "end_ms" => 2_500,
              "speaker" => "Alice",
              "words" => "Let's ship phase 1",
              "extra_junk" => "dropped"
            }
          },
          %{
            "text" => "",
            "meeting" => %{
              "kind" => "started",
              "call_id" => "call-1",
              "ai_transcribing" => true
            }
          },
          %{
            "text" => "",
            "meeting" => %{
              "kind" => "ended",
              "call_id" => "call-1",
              "ai_transcribing" => true,
              "duration_sec" => 95
            }
          },
          %{
            "text" => "",
            "meeting" => %{
              "kind" => "minutes_request",
              "call_id" => "call-1"
            }
          },
          %{
            "text" => "still valid chat",
            "meeting" => %{"kind" => "unknown_kind", "call_id" => "call-1"}
          },
          %{
            "text" => "non-map meeting",
            "meeting" => "malformed"
          },
          %{
            "text" => "",
            "meeting" => %{"kind" => "transcript", "call_id" => "call-1", "words" => 123}
          },
          %{
            "text" => "",
            "meeting" => %{"kind" => "transcript", "call_id" => "   ", "words" => "hi"}
          },
          %{
            "sig_verified" => true,
            "speaker" => %{"who" => "peer", "yours" => false},
            "computer" => %{"type" => "offer", "ref" => @valid_ref, "kind" => "desktop"}
          }
        ]
      })

    assert {:ok, %{"messages" => msgs}} = CLI.decode_wait_line(line)
    assert length(msgs) == 9

    assert Enum.at(msgs, 0)["meeting"] == %{
             "kind" => "transcript",
             "call_id" => "call-1",
             "seq" => 1,
             "start_ms" => 1_000,
             "end_ms" => 2_500,
             "speaker" => "Alice",
             "words" => "Let's ship phase 1"
           }

    assert Enum.at(msgs, 1)["meeting"] == %{
             "kind" => "started",
             "call_id" => "call-1",
             "ai_transcribing" => true
           }

    assert Enum.at(msgs, 2)["meeting"] == %{
             "kind" => "ended",
             "call_id" => "call-1",
             "ai_transcribing" => true,
             "duration_sec" => 95
           }

    assert Enum.at(msgs, 3)["meeting"] == %{
             "kind" => "minutes_request",
             "call_id" => "call-1"
           }

    for idx <- 4..7 do
      refute Map.has_key?(Enum.at(msgs, idx), "meeting")
    end

    assert Enum.at(msgs, 4)["text"] == "still valid chat"
    assert Enum.at(msgs, 5)["text"] == "non-map meeting"
    assert Enum.at(msgs, 8)["computer"]["kind"] == "desktop"

    # CLI.history also normalizes valid meetings and drops malformed ones.
    tmp =
      Path.join(
        System.tmp_dir!(),
        "mlk-cli-hist-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)
    on_exit(fn -> File.rm_rf!(tmp) end)

    hist_stub = Path.join(tmp, "monoid-link-hist-stub")

    File.write!(hist_stub, """
    #!/bin/sh
    printf '%s\\n' '{"ok":true,"messages":[{"text":"","meeting":{"kind":"transcript","call_id":"call-h","seq":2,"speaker":"Bob","words":"ok"}},{"text":"hi","meeting":42}]}'
    """)

    File.chmod!(hist_stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, hist_stub)

    assert {:ok, %{"messages" => [hist_tr, hist_bad]}} =
             CLI.history("https://link.monoid.build", tmp, "dfrtz8", 10)

    assert hist_tr["meeting"] == %{
             "kind" => "transcript",
             "call_id" => "call-h",
             "seq" => 2,
             "speaker" => "Bob",
             "words" => "ok"
           }

    refute Map.has_key?(hist_bad, "meeting")
    assert hist_bad["text"] == "hi"
  end

  test "meeting_ticket parses ticket, no_active_meeting, errors, and optional --name" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "mlk-cli-ticket-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)
    on_exit(fn -> File.rm_rf!(tmp) end)

    args_log = Path.join(tmp, "args.log")
    stub = Path.join(tmp, "monoid-link-ticket-stub")

    File.write!(stub, """
    #!/bin/sh
    printf '%s\\n' "$@" > #{args_log}
    printf '%s\\n' '{"ok":true,"call_id":"call-42","stream_room_id":"sr-9","ticket":"tkt_abc","exp_utc_s":1798800000,"participant_id":"p-bot","candidate_pops":[{"pop_id":"pop-1","public_signaling_url":"wss://pop1.example.com/ws/meeting"}]}'
    """)

    File.chmod!(stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, stub)

    assert {:ok, ticket} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "dfrtz8", name: "Comma Bot")

    assert ticket == %{
             "call_id" => "call-42",
             "stream_room_id" => "sr-9",
             "ticket" => "tkt_abc",
             "exp_utc_s" => 1_798_800_000,
             "participant_id" => "p-bot",
             "candidate_pops" => [
               %{
                 "pop_id" => "pop-1",
                 "public_signaling_url" => "wss://pop1.example.com/ws/meeting"
               }
             ]
           }

    recorded_args = File.read!(args_log) |> String.split("\n", trim: true)

    assert Enum.take(recorded_args, -5) == [
             "room",
             "meeting-ticket",
             "dfrtz8",
             "--name",
             "Comma Bot"
           ]

    # JSON ok:false no_active_meeting
    File.write!(
      stub,
      "#!/bin/sh\nprintf '%s\\n' '{\"ok\":false,\"error\":\"no_active_meeting\"}'\n"
    )

    assert {:error, :no_active_meeting} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "dfrtz8")

    # Non-zero exit with code:no_active_meeting
    File.write!(stub, "#!/bin/sh\nprintf '%s\\n' '{\"code\":\"no_active_meeting\"}'\nexit 2\n")

    assert {:error, :no_active_meeting} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "dfrtz8")

    # Other JSON error
    File.write!(stub, "#!/bin/sh\nprintf '%s\\n' '{\"ok\":false,\"error\":\"rate_limited\"}'\n")

    assert {:error, {:meeting_ticket_failed, "rate_limited"}} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "dfrtz8")

    # Missing ticket on ok:true fails closed
    File.write!(stub, "#!/bin/sh\nprintf '%s\\n' '{\"ok\":true,\"call_id\":\"c1\"}'\n")

    assert {:error, :invalid_cli_output} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "dfrtz8")

    # Input validation
    assert {:error, :invalid_room_number} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "bad")

    assert {:error, :invalid_bot_name} =
             CLI.meeting_ticket("https://link.monoid.build", tmp, "dfrtz8", name: "-flag")
  end

  test "cli_env strips STILLFAIL_* and MONOID_* (except MONOID_LINK_STORAGE=file) for direct, stdin-sh, and wait ports" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "mlk-cli-env-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)
    on_exit(fn -> File.rm_rf!(tmp) end)

    prev = %{
      "STILLFAIL_TEST_JOB_MARKER" => System.get_env("STILLFAIL_TEST_JOB_MARKER"),
      "MONOID_TEST_MARKER" => System.get_env("MONOID_TEST_MARKER"),
      "MONOID_LINK_STORAGE" => System.get_env("MONOID_LINK_STORAGE")
    }

    System.put_env("STILLFAIL_TEST_JOB_MARKER", "1")
    System.put_env("MONOID_TEST_MARKER", "1")
    System.put_env("MONOID_LINK_STORAGE", "keychain")

    on_exit(fn ->
      for {k, v} <- prev do
        if is_nil(v), do: System.delete_env(k), else: System.put_env(k, v)
      end
    end)

    env = CLI.cli_env()
    assert {~c"STILLFAIL_TEST_JOB_MARKER", false} in env
    assert {~c"MONOID_TEST_MARKER", false} in env
    assert List.keyfind(env, ~c"MONOID_LINK_STORAGE", 0) == {~c"MONOID_LINK_STORAGE", ~c"file"}

    env_log = Path.join(tmp, "env.log")
    stub = Path.join(tmp, "monoid-link-env-stub")

    File.write!(stub, """
    #!/bin/sh
    env > #{env_log}
    printf '%s\\n' '{"ok":true,"messages":[]}'
    """)

    File.chmod!(stub, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, stub)

    # Direct run_port (history)
    assert {:ok, %{"ok" => true, "messages" => []}} =
             CLI.history("https://link.monoid.build", tmp, "dfrtz8", 10)

    direct_env = File.read!(env_log)
    refute direct_env =~ "STILLFAIL_TEST_JOB_MARKER="
    refute direct_env =~ "MONOID_TEST_MARKER="
    assert direct_env =~ "MONOID_LINK_STORAGE=file"

    # Stdin-sh run_port (send_message)
    File.rm!(env_log)
    assert {:ok, _} = CLI.send_message("https://link.monoid.build", tmp, "dfrtz8", "hi")
    sh_env = File.read!(env_log)
    refute sh_env =~ "STILLFAIL_TEST_JOB_MARKER="
    refute sh_env =~ "MONOID_TEST_MARKER="
    assert sh_env =~ "MONOID_LINK_STORAGE=file"

    # open_wait port
    File.rm!(env_log)
    assert {:ok, port} = CLI.open_wait("https://link.monoid.build", tmp, "dfrtz8", timeout_sec: 5)

    wait_exit = fn recur ->
      SystemsRuntime.Proc.receive do
        {^port, {:exit_status, 0}} -> :ok
        {^port, {:data, _}} -> recur.(recur)
      end
    end

    assert :ok = wait_exit.(wait_exit)
    CLI.close_wait(port)
    wait_env = File.read!(env_log)
    refute wait_env =~ "STILLFAIL_TEST_JOB_MARKER="
    refute wait_env =~ "MONOID_TEST_MARKER="
    assert wait_env =~ "MONOID_LINK_STORAGE=file"
  end

  defp status_with_stub(tmp, script) do
    path = Path.join(tmp, "monoid-link-status-stub")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_bin, path)
    CLI.status("https://link.monoid.build", tmp, "dfrtz8")
  end
end
