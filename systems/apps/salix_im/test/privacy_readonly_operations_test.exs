defmodule SalixIM.PrivacyReadonlyOperationsTest do
  @moduledoc """
  The operations a privacy chat's Worker runs as the person with their
  read-only sign-in (`OperationRegistry.privacy_readonly_api_names/1`): the
  same for Feishu and Lark, reads only, each run as a signed-in person (never
  only as the app), and each reading only with the read-only scopes the
  sign-in asks for.
  """
  use ExUnit.Case, async: true

  alias SalixIM.Provider.Lark.Manual
  alias SalixIM.Provider.OperationRegistry
  alias SalixStore.OAuth.LarkDevice

  @operations ~w(fetch_doc get_base get_minute get_sheet get_sheet_range list_base_fields
                 list_base_records list_doc_comments list_drive_files list_minutes
                 list_wiki_nodes list_wiki_spaces search_docs)

  test "Feishu and Lark offer the same read-only operations, and each is a read the registry knows" do
    for provider <- ~w(feishu lark) do
      names = OperationRegistry.privacy_readonly_api_names(provider)

      assert Enum.map(names, &String.replace_prefix(&1, provider <> ".", "")) == @operations
      assert names == LarkDevice.privacy_readonly_api_names(provider)

      # Each runs as a person: it takes the signed-in `account`.
      as_person =
        if provider == "feishu",
          do:
            OperationRegistry.feishu_account_api_names() ++
              OperationRegistry.feishu_meeting_api_names(),
          else: Manual.account_api_names() ++ Manual.meeting_api_names()

      for name <- names do
        assert {:ok, %{"safety" => "read"}} = OperationRegistry.metadata(provider, name)
        assert name in as_person, name
      end
    end

    for provider <- ~w(slack telegram internal),
        do: assert(OperationRegistry.privacy_readonly_api_names(provider) == [])
  end

  test "the operations read only with the read-only scopes of the sign-in" do
    readonly = LarkDevice.privacy_readonly_scopes("feishu")
    assert readonly == LarkDevice.privacy_readonly_scopes("lark")

    scopes = LarkDevice.privacy_readonly_operation_scopes()
    assert scopes |> Map.keys() |> Enum.sort() == @operations

    for {operation, needed} <- scopes do
      assert needed != [], operation
      assert needed -- readonly == [], operation
    end

    refute Enum.any?(
             readonly,
             &(String.contains?(&1, ["write", "send", "calendar", "contact"]) or
                 &1 in ~w(docx:document drive:drive wiki:wiki sheets:spreadsheet bitable:app))
           )
  end
end
