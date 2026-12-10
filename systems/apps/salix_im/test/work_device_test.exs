defmodule SalixIM.WorkDeviceTest do
  use ExUnit.Case, async: true

  alias SalixIM.WorkDevice

  test "only the Task's Worker is told the computer the person chose for it" do
    refs = WorkDevice.put(%{}, %{"device_id" => "dev_mac", "name" => "Studio Mac"})

    assert [line] =
             WorkDevice.context_lines(%{
               "participant_role_label" => "worker",
               "conversation_source_refs" => refs
             })

    assert line =~ ~s("device_id":"dev_mac")

    assert [] ==
             WorkDevice.context_lines(%{
               "participant_role_label" => "delegator",
               "conversation_source_refs" => refs
             })

    assert [] ==
             WorkDevice.context_lines(%{
               "participant_role_label" => "worker",
               "conversation_source_refs" => %{}
             })

    assert WorkDevice.put(%{"a" => 1}, nil) == %{"a" => 1}
  end
end
