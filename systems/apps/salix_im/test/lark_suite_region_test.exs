defmodule SalixIM.LarkSuiteRegionTest do
  use ExUnit.Case, async: false

  alias SalixIM.Provider.{Feishu, Lark}
  alias SalixIM.Provider.LarkSuite.Region
  alias SystemsRuntime.ETS

  test "Feishu and Lark use their own default OpenAPI endpoints and overrides" do
    assert %{api_base: "https://open.feishu.cn/open-apis", api_base_env: :feishu_api_base_url} =
             Region.feishu()

    assert %{api_base: "https://open.larksuite.com/open-apis", api_base_env: :lark_api_base_url} =
             Region.lark()
  end

  test "the provider APIs own distinct token and directory-member caches" do
    for {api, token_cache, member_cache} <- [
          {Feishu.API, :salix_im_feishu_tenant_token_cache, :salix_im_feishu_app_member_cache},
          {Lark.API, :salix_im_lark_tenant_token_cache, :salix_im_lark_app_member_cache}
        ] do
      owner = Process.whereis(api)
      assert is_pid(owner)
      assert ETS.info(token_cache, :owner) == owner
      assert ETS.info(member_cache, :owner) == owner
    end
  end

  test "the same app secret still opens each region's existing resource references" do
    connect = %{"app_id" => "cli_fixture", "app_secret" => "synthetic-secret"}
    scope = "fixture-connect"
    # References made with the wire format and signing domains before extraction.
    feishu_ref =
      "fr2.b21fZml4dHVyZQBmaWxlX2ZpeHR1cmUAZmlsZQ.SqIySEpwOa7c7aH9afA5idZZFm-zrMBxDMKlHTlkg-s"

    lark_ref =
      "lr1.b21fZml4dHVyZQBmaWxlX2ZpeHR1cmUAZmlsZQ.YCNmQitAJUqvdjPKg8Ilrt3YokIXVd7sfrA46nnHJbA"

    locator = %{
      "message_id" => "om_fixture",
      "file_key" => "file_fixture",
      "resource_type" => "file"
    }

    assert {:ok, feishu_key} = Feishu.API.resource_ref_signing_key(connect)
    assert {:ok, lark_key} = Lark.API.resource_ref_signing_key(connect)

    assert {:ok, ^locator} = Feishu.ResourceRef.decode(feishu_ref, scope, feishu_key)
    assert {:ok, ^locator} = Lark.ResourceRef.decode(lark_ref, scope, lark_key)
    assert {:error, _} = Feishu.ResourceRef.decode(lark_ref, scope, feishu_key)
    assert {:error, _} = Lark.ResourceRef.decode(feishu_ref, scope, lark_key)

    assert {:ok, ^feishu_ref} =
             Feishu.ResourceRef.encode(scope, feishu_key, "om_fixture", "file_fixture", "file")

    assert {:ok, ^lark_ref} =
             Lark.ResourceRef.encode(scope, lark_key, "om_fixture", "file_fixture", "file")
  end
end
