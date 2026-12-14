defmodule SalixIM.Provider.LarkSuite.MissingScopeTest do
  use SystemsClock.Case, async: true

  alias SalixIM.Provider.LarkSuite.API

  # Feishu's refusal of the message history names a retired scope first
  # (`GET /open-apis/im/v1/messages`): the app is told one it can be given.
  test "a refusal names the first alternative an app can be given" do
    reason =
      "Feishu API error 99991672 (HTTP 400): Access denied. One of the following scopes is required: " <>
        "[im:message.history:readonly, im:message, im:message:readonly]."

    assert API.missing_scope_alternatives(reason) ==
             ~w(im:message.history:readonly im:message im:message:readonly)

    assert API.missing_scope(reason) == "im:message"

    assert API.provider_error(
             99_991_672,
             reason,
             400,
             nil,
             SalixIM.Provider.LarkSuite.Region.feishu()
           ) =~
             "permission im:message;"
  end

  test "a refusal that names only retired scopes names none" do
    assert API.missing_scope(
             "One of the following scopes is required: [im:message.history:readonly]"
           ) ==
             nil
  end

  test "a single needed scope and the first of a list stay as they were" do
    assert API.missing_scope("Access denied. need scope: im:chat:readonly") == "im:chat:readonly"

    assert API.missing_scope(
             "Access denied. One of the following scopes is required: [im:chat:readonly, im:chat]."
           ) == "im:chat:readonly"
  end

  test "99991679 under the user identity skips app-only and retired scopes on Feishu and Lark" do
    reason =
      "Unauthorized. required one of these privileges under the user identity: " <>
        "[im:message:send, im:message.history:readonly, im:message]."

    assert API.missing_scope_alternatives(reason) ==
             ~w(im:message:send im:message.history:readonly im:message)

    assert API.missing_user_scope(reason) == "im:message"

    for region <- [
          SalixIM.Provider.LarkSuite.Region.feishu(),
          SalixIM.Provider.LarkSuite.Region.lark()
        ] do
      error = API.provider_error(99_991_679, reason, 400, nil, region)
      assert error =~ "user permission im:message"
      refute error =~ "permission im:message:send;"
    end
  end
end
