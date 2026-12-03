defmodule Vagus.App.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias Vagus.App.Capabilities

  @both %{"app_drop_net_raw" => true, "app_reduced_capabilities" => true}

  test "nothing is dropped with both flags off or missing" do
    assert Capabilities.dropped([], %{}) == []

    assert Capabilities.dropped([], %{
             "app_drop_net_raw" => false,
             "app_reduced_capabilities" => false
           }) == []
  end

  test "each flag drops its own capabilities" do
    assert Capabilities.dropped([], %{"app_drop_net_raw" => true}) == ["NET_RAW"]

    assert Capabilities.dropped([], %{"app_reduced_capabilities" => true}) ==
             ["AUDIT_WRITE", "MKNOD", "SETFCAP"]

    assert Capabilities.dropped([], @both) == ["NET_RAW", "AUDIT_WRITE", "MKNOD", "SETFCAP"]
  end

  test "a capability the app asks for is kept" do
    assert Capabilities.dropped(["NET_RAW", "NET_ADMIN"], @both) ==
             ["AUDIT_WRITE", "MKNOD", "SETFCAP"]

    assert Capabilities.dropped(["MKNOD"], @both) == ["NET_RAW", "AUDIT_WRITE", "SETFCAP"]
  end
end
