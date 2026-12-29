defmodule SalixIM.InlineUITest do
  use ExUnit.Case, async: false

  alias SalixIM.InlineUI

  defmodule FakeWorkspace do
    def write(agent_id, path, body) do
      key = {__MODULE__, agent_id, path}
      Process.put(key, body)
      {:ok, %{"path" => path}}
    end

    def file_ref(agent_id, path) do
      # Deterministic uuid per (agent_id, path) to mirror real VFS CAS behavior
      hash = :crypto.hash(:sha256, agent_id <> ":" <> path) |> Base.encode16(case: :lower)
      {:ok, %{"uuid" => "ui-" <> binary_part(hash, 0, 16)}}
    end
  end

  setup do
    prev_ws = SystemsRuntime.get_env(:salix_im, :agent_workspace_mod)
    prev_flag = SystemsRuntime.get_env(:salix_store, :intelligent_ui_enabled)
    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, FakeWorkspace)
    SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, true)

    on_exit(fn ->
      if prev_ws,
        do: SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, prev_ws),
        else: SystemsRuntime.delete_env(:salix_im, :agent_workspace_mod)

      if is_nil(prev_flag),
        do: SystemsRuntime.delete_env(:salix_store, :intelligent_ui_enabled),
        else: SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, prev_flag)
    end)

    :ok
  end

  test "feature flag disabled leaves inline <UI> untouched (P0-2)" do
    SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, false)
    content = [%{"type" => "text", "text" => "<UI><Surface><Text>Hi</Text></Surface></UI>"}]
    assert {:ok, ^content} = InlineUI.normalize_agent_content("agent-1", content)
  end

  test "compiles inline <UI>...</UI> to CIR v1, writes VFS CAS, and emits data-carrying summary" do
    content = [
      %{
        "type" => "text",
        "text" => """
        Here is the status:
        <UI title="Server Status" icon="activity">
          const data = useData({ host: "pvg-01", cpu: 42 });
          <Surface><Metric label="CPU" value={data.cpu} unit="%" /></Surface>
        </UI>
        Done.
        """
      }
    ]

    assert {:ok, [before_b, ui_b, after_b]} =
             InlineUI.normalize_agent_content("agent-1", content, tool_call_id: "tc_1")

    assert before_b == %{"type" => "text", "text" => "Here is the status:"}
    assert after_b == %{"type" => "text", "text" => "Done."}
    assert ui_b["type"] == "dynamic_ui"
    assert ui_b["version"] == 6
    assert String.starts_with?(ui_b["path"], "/.salix/ui/")
    assert ui_b["summary"] =~ "Server Status"
    assert ui_b["summary"] =~ "CPU: 42%"

    saved = Process.get({FakeWorkspace, "agent-1", ui_b["path"]})
    decoded = Jason.decode!(saved)
    assert decoded["version"] == 6
    assert decoded["format"] == "cir/1"
    assert decoded["nodes"] |> Enum.any?(&(&1["type"] == "Surface"))
  end

  test "P1-2: idempotent retry with same tool_call_id returns identical path and ui_ref" do
    content = [
      %{
        "type" => "text",
        "text" => """
        <UI title="Retry Test">
          <Surface><Text>Deterministic</Text></Surface>
        </UI>
        """
      }
    ]

    assert {:ok, [b1]} =
             InlineUI.normalize_agent_content("agent-1", content, tool_call_id: "tc_same")

    assert {:ok, [b2]} =
             InlineUI.normalize_agent_content("agent-1", content, tool_call_id: "tc_same")

    assert b1["path"] == b2["path"]
    assert b1["ui_ref"] == b2["ui_ref"]
    assert b1["file_name"] == b2["file_name"]
  end

  test "ignores <UI> inside fenced blocks, ~~~ blocks, and inline backticks" do
    content = [
      %{
        "type" => "text",
        "text" => """
        Inline `<UI><Surface><Text>no</Text></Surface></UI>`
        ```jsx
        <UI><Surface><Text>no</Text></Surface></UI>
        ```
        ~~~
        <UI><Surface><Text>no</Text></Surface></UI>
        ~~~
        """
      }
    ]

    assert {:ok, ^content} = InlineUI.normalize_agent_content("agent-1", content)
  end

  test "P0-4: JSX text with apostrophes, quotes, URLs, backticks, globs, and stray backtick before <UI> does not break scanning" do
    cases = [
      "<UI><Surface><Text>Don't panic</Text></Surface></UI> after",
      "<UI><Text>It's Bob's</Text></UI>",
      "<UI><Text>see https://example.com/x</Text></UI> after",
      "<UI><Text>27\" monitor</Text></UI>",
      "<UI><Text>press ` key</Text></UI>",
      "<UI><Text>src/*.ts</Text></UI>",
      "Press ` to open.\n<UI><Text>x</Text></UI>"
    ]

    for text <- cases do
      assert {:ok, blocks} =
               InlineUI.normalize_agent_content("agent-1", [%{"type" => "text", "text" => text}])

      assert Enum.any?(blocks, &(&1["type"] == "dynamic_ui")),
             "expected dynamic_ui block for: #{inspect(text)}, got: #{inspect(blocks)}"
    end
  end

  test "P0-4: rejects unclosed <UI>, multiple <UI> blocks, and <UI> alongside dynamic_ui (no raw JSX leak)" do
    unclosed = [%{"type" => "text", "text" => "Hello <UI><Surface><Text>open"}]
    assert {:error, msg} = InlineUI.normalize_agent_content("agent-1", unclosed)
    assert msg =~ "unclosed"

    two_same_block = [
      %{"type" => "text", "text" => "<UI><Text>a</Text></UI> mid <UI><Text>b</Text></UI>"}
    ]

    assert {:error, msg2} = InlineUI.normalize_agent_content("agent-1", two_same_block)
    assert msg2 =~ "at most one"

    two_blocks = [
      %{"type" => "text", "text" => "<UI><Text>a</Text></UI>"},
      %{"type" => "text", "text" => "<UI><Text>b</Text></UI>"}
    ]

    assert {:error, msg3} = InlineUI.normalize_agent_content("agent-1", two_blocks)
    assert msg3 =~ "at most one"

    with_card = [
      %{"type" => "dynamic_ui", "ui_ref" => "existing"},
      %{"type" => "text", "text" => "<UI><Text>b</Text></UI>"}
    ]

    assert {:error, msg4} = InlineUI.normalize_agent_content("agent-1", with_card)
    assert msg4 =~ "already contains"
  end
end
