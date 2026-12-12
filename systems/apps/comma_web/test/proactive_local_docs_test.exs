defmodule CommaWeb.ProactiveLocalDocsTest do
  use ExUnit.Case, async: true

  alias CommaWeb.ProactiveLocalDocs

  @doc_input %{"name" => "README.md", "excerpt" => "TODO"}
  @draft %{title: "Next steps", markdown: "Update README.md before release"}

  test "short excerpts do not discard a draft" do
    for excerpt <- ["TODO", " private words from the document "] do
      read = %{"local_docs" => [%{@doc_input | "excerpt" => excerpt}]}

      assert :ok =
               ProactiveLocalDocs.check_output(%{@draft | markdown: "Notes: " <> excerpt}, read)
    end
  end

  test "a file name in the title, root messages or edge messages can recur in the draft" do
    messages = [%{"text" => "Please update README.md."}]

    for discussion <- [
          %{"title" => "Changes to README.md"},
          %{"messages" => messages},
          %{"edges" => [%{}, %{"messages" => messages}]}
        ] do
      read = Map.put(discussion, "local_docs", [@doc_input])
      assert :ok = ProactiveLocalDocs.check_output(@draft, read)
    end
  end

  test "a file name in metadata alone still blocks the draft" do
    read = %{"local_docs" => [@doc_input], "messages" => [%{"id" => "README.md"}]}
    assert {:error, :local_document_echo} = ProactiveLocalDocs.check_output(@draft, read)
  end

  test "a trimmed 32-byte excerpt still blocks demo HTML even when the name is known" do
    excerpt = String.duplicate("字", 10) <> "ab"
    doc = %{@doc_input | "excerpt" => "  " <> excerpt <> "\n"}
    read = %{"local_docs" => [doc], "title" => "Update README.md"}

    draft = %{
      title: "Demo",
      markdown: "",
      artifact_kind: "demo",
      artifact_bytes: "<p>#{excerpt}</p>"
    }

    assert {:error, :local_document_echo} = ProactiveLocalDocs.check_output(draft, read)
  end
end
