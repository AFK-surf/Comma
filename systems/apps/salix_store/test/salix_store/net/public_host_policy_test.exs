defmodule SalixStore.Net.PublicHostPolicyTest do
  use ExUnit.Case, async: true

  alias SalixStore.Net.PublicHostPolicy

  test "blocks internal hostnames including trailing dots" do
    for host <- [
          "localhost",
          "localhost.",
          "LOCALHOST..",
          "localhost.localdomain",
          "api.localhost",
          "api.localhost.",
          "printer.local",
          "metadata.google.internal",
          "metadata.google.internal.",
          "db.default.svc",
          "db.default.svc.cluster.local",
          "db.default.svc.cluster.local."
        ] do
      assert PublicHostPolicy.blocked_name?(host), "expected #{host} to be blocked"
    end

    for host <- ["example.com", "api.github.com", "internal.example.com", "local.example.org"] do
      refute PublicHostPolicy.blocked_name?(host), "expected #{host} to be allowed"
    end
  end

  test "blocks RFC 6890 IPv4 and IPv6 special/embedded ranges and allows global unicast" do
    blocked = [
      # IPv4
      {0, 0, 0, 0},
      {10, 0, 0, 1},
      {100, 64, 0, 1},
      {100, 127, 255, 254},
      {127, 0, 0, 1},
      {169, 254, 169, 254},
      {172, 16, 0, 1},
      {172, 31, 255, 254},
      {192, 0, 0, 1},
      {192, 0, 2, 1},
      {192, 88, 99, 1},
      {192, 168, 1, 1},
      {198, 18, 0, 1},
      {198, 19, 255, 254},
      {198, 51, 100, 1},
      {203, 0, 113, 1},
      {224, 0, 0, 1},
      {240, 0, 0, 1},
      # IPv6 loopback / unspecified / IPv4-compatible (::/96)
      {0, 0, 0, 0, 0, 0, 0, 0},
      {0, 0, 0, 0, 0, 0, 0, 1},
      {0, 0, 0, 0, 0, 0, 0x7F00, 0x0001},
      {0, 0, 0, 0, 0, 0, 0x0808, 0x0808},
      # IPv4-mapped private/metadata
      {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
      {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
      # IPv4-translated
      {0, 0, 0, 0, 0xFFFF, 0, 0x7F00, 0x0001},
      # NAT64 well-known (64:ff9b::/96) and local-use (64:ff9b:1::/48)
      {0x0064, 0xFF9B, 0, 0, 0, 0, 0x7F00, 0x0001},
      {0x0064, 0xFF9B, 1, 0, 0, 0, 0x0A00, 0x0001},
      # Discard-Only (100::/64)
      {0x0100, 0, 0, 0, 0, 0, 0, 1},
      # IETF Protocol Assignments (2001::/23: Teredo, Benchmarking, ORCHIDv2, etc.),
      # Documentation (2001:db8::/32, 3fff::/20), 6to4 (2002::/16), and non-2000::/3 (5f00::/16)
      {0x2001, 0x0000, 0x4136, 0xE378, 0x8000, 0x63BF, 0x3FFF, 0xFDD2},
      {0x2001, 0x0002, 0, 0, 0, 0, 0, 1},
      {0x2001, 0x0010, 0, 0, 0, 0, 0, 1},
      {0x2001, 0x0020, 0, 0, 0, 0, 0, 1},
      {0x2001, 0x002F, 0xFFFF, 0, 0, 0, 0, 1},
      {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
      {0x3FFF, 0, 0, 0, 0, 0, 0, 1},
      {0x5F00, 0, 0, 0, 0, 0, 0, 1},
      # 6to4 (2002::/16)
      {0x2002, 0x7F00, 0x0001, 0, 0, 0, 0, 1},
      # ULA / Link-Local / Site-Local / Multicast
      {0xFC00, 0, 0, 0, 0, 0, 0, 1},
      {0xFD12, 0, 0, 0, 0, 0, 0, 1},
      {0xFE80, 0, 0, 0, 0, 0, 0, 1},
      {0xFEC0, 0, 0, 0, 0, 0, 0, 1},
      {0xFF02, 0, 0, 0, 0, 0, 0, 1}
    ]

    for addr <- blocked do
      assert PublicHostPolicy.blocked_address?(addr), "expected #{inspect(addr)} to be blocked"
    end

    allowed = [
      {1, 1, 1, 1},
      {8, 8, 8, 8},
      {93, 184, 216, 34},
      {0, 0, 0, 0, 0, 0xFFFF, 0x5DB8, 0xD822},
      {0x2606, 0x2800, 0x0220, 0x0001, 0x0248, 0x1893, 0x25C8, 0x1946}
    ]

    for addr <- allowed do
      refute PublicHostPolicy.blocked_address?(addr), "expected #{inspect(addr)} to be allowed"
    end
  end
end
