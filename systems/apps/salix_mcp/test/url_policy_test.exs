defmodule SalixMCP.URLPolicyTest do
  use ExUnit.Case, async: false

  alias SalixMCP.URLPolicy

  defmodule FakeResolver do
    def getaddrs(~c"fake-ip.example.test", :inet), do: {:ok, [{198, 18, 0, 1}]}
    def getaddrs(~c"fake-ip.example.test", :inet6), do: {:ok, []}
    def getaddrs(~c"public.example.test", :inet), do: {:ok, [{93, 184, 216, 34}]}
    def getaddrs(~c"public.example.test", :inet6), do: {:ok, []}
    def getaddrs(_host, _family), do: {:error, :nxdomain}
  end

  setup do
    prev_resolver = SystemsRuntime.get_env(:salix_mcp, :resolver)
    prev_private = SystemsRuntime.get_env(:salix_mcp, :allow_private_http_targets)

    SystemsRuntime.put_env(:salix_mcp, :resolver, FakeResolver)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, false)

    on_exit(fn ->
      if is_nil(prev_resolver),
        do: SystemsRuntime.delete_env(:salix_mcp, :resolver),
        else: SystemsRuntime.put_env(:salix_mcp, :resolver, prev_resolver)

      if is_nil(prev_private),
        do: SystemsRuntime.delete_env(:salix_mcp, :allow_private_http_targets),
        else: SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, prev_private)
    end)

    :ok
  end

  test "rejects internal names, trailing dots, NAT64/6to4/discard/IPv4-compatible, and benchmarking fake-IP without DoH fallback" do
    for blocked_url <- [
          "https://localhost./mcp",
          "https://metadata.google.internal/computeMetadata/v1/",
          "https://service.default.svc.cluster.local./mcp",
          "https://[64:ff9b::169.254.169.254]/mcp",
          "https://[64:ff9b:1::10.0.0.1]/mcp",
          "https://[100::1]/mcp",
          "https://[2002:7f00:1::1]/mcp",
          "https://[::127.0.0.1]/mcp",
          "https://fake-ip.example.test/mcp"
        ] do
      assert {:error, {:bad_request, _}} = URLPolicy.public_http_target(blocked_url),
             "expected #{blocked_url} to be rejected"
    end
  end

  test "pins public targets preserving host header and TLS SNI" do
    assert {:ok, target} = URLPolicy.public_http_target("https://public.example.test/mcp?x=1")
    assert target.url == "https://93.184.216.34:443/mcp?x=1"
    assert target.host_header == "public.example.test"
    assert target.connect_options == [hostname: "public.example.test"]
    assert target.inet6 == false
  end
end
