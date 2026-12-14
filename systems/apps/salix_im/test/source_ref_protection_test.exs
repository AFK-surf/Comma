defmodule SalixIM.SourceRefProtectionTest do
  use SystemsClock.Case, async: true

  alias SalixIM.SourceRefProtection

  @key "meeting_activation_refs"
  @value %{"meeting_id" => "meeting-1"}

  test "generic updates may preserve but cannot add, remove, or replace protected refs" do
    assert :ok =
             SourceRefProtection.validate_update(
               %{@key => @value, "calendar_event" => "event-1"},
               %{@key => @value, "calendar_event" => "event-2"}
             )

    assert {:error, {:bad_request, "meeting_activation_refs are product-owned"}} =
             SourceRefProtection.validate_update(%{}, %{@key => @value})

    assert {:error, {:bad_request, "meeting_activation_refs are product-owned"}} =
             SourceRefProtection.validate_update(%{@key => @value}, %{})

    assert {:error, {:bad_request, "meeting_activation_refs are product-owned"}} =
             SourceRefProtection.validate_update(
               %{@key => @value},
               %{@key => %{"meeting_id" => "meeting-2"}}
             )
  end

  test "generic create cannot introduce protected refs" do
    assert :ok = SourceRefProtection.validate_create(%{"calendar_event" => "event-1"})

    assert {:error, {:bad_request, "meeting_activation_refs are product-owned"}} =
             SourceRefProtection.validate_create(%{@key => @value})

    assert {:error, {:bad_request, "meeting_activation_refs are product-owned"}} =
             SourceRefProtection.validate_create(%{meeting_activation_refs: @value})
  end

  test "ordinary refs are not protected" do
    assert :ok = SourceRefProtection.validate_create(%{"ordinary" => "value"})
    assert :ok = SourceRefProtection.validate_update(%{"ordinary" => "before"}, %{})
  end
end
