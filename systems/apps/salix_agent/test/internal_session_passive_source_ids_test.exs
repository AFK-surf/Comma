defmodule SalixAgent.InternalSessionPassiveSourceIdsTest do
  use ExUnit.Case, async: true

  alias SalixAgent.InternalSession

  @meeting "meeting-activation:mtg_1"
  @person "im_provider:feishu:om_person"

  test "context-only inputs next to an input that woke the activation are passive" do
    assert InternalSession.passive_source_ids([@meeting, @person], [@meeting]) == [@meeting]
  end

  test "an activation of context-only inputs alone has no passive source" do
    # A CMFT Session stages every input `no_wake`: the inputs a call names are
    # the ones it answers, so a meeting among them still restricts the call.
    assert InternalSession.passive_source_ids([@meeting], [@meeting]) == []
  end

  test "an activation without context-only inputs has no passive source" do
    assert InternalSession.passive_source_ids([@meeting, @person], []) == []
    assert InternalSession.passive_source_ids([], []) == []
  end

  test "a malformed argument has no passive source" do
    assert InternalSession.passive_source_ids(nil, [@meeting]) == []
    assert InternalSession.passive_source_ids([@person], nil) == []
  end
end
