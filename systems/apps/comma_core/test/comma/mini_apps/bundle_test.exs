defmodule Comma.MiniApps.BundleTest do
  # A few MiB of gzip can hold anything: the source archive's uncompressed
  # bytes are capped before any tar table reads them (a tar table with
  # :compressed inflates the whole stream first), and every entry counts
  # toward the file cap, not only regular files.
  use ExUnit.Case, async: true

  alias Comma.MiniApps.Bundle

  test "bounded_gunzip caps the uncompressed bytes and refuses broken streams" do
    content = :binary.copy("x", 300 * 1024)
    gz = :zlib.gzip(content)

    assert {:ok, ^content} = Bundle.bounded_gunzip(gz, 256 * 1024 * 1024)
    assert {:error, :too_large} = Bundle.bounded_gunzip(gz, 1024)

    # A stream that ends before any content, and one that is no gzip at all.
    assert {:ok, ""} = Bundle.bounded_gunzip(binary_part(gz, 0, 8), 1024)
    assert {:error, :bad_gzip} = Bundle.bounded_gunzip(<<0x1F, 0x8B, "garbage">>, 1024)

    # A plain (non-gzip) binary passes the same cap, not by existing alone.
    assert {:ok, "plain"} = Bundle.bounded_gunzip("plain", 1024)
    assert {:error, :too_large} = Bundle.bounded_gunzip(content, 1024)
  end

  test "inspect_source refuses an archive past the uncompressed cap" do
    # 300 MiB of zeros gzip to a few hundred KiB: the compressed-size cap
    # holds, and the uncompressed cap is what refuses it, on the inflate
    # itself.
    path = tmp("too-big.tar.gz")
    File.write!(path, big_gzip(300 * 1024 * 1024))
    on_exit(fn -> File.rm(path) end)

    assert {:error, [message]} = Bundle.inspect_source(path)
    assert message =~ "larger than 256 MiB uncompressed"
  end

  test "inspect_source accepts a bounded archive and counts every entry, not only files" do
    path = tmp("small.tar.gz")
    :ok = :erl_tar.create(String.to_charlist(path), [{~c"payload.bin", "x"}], [:compressed])
    on_exit(fn -> File.rm(path) end)
    assert :ok = Bundle.inspect_source(path)

    # Count directories without creating and removing thousands of them on disk.
    many = tmp("many-entries.tar.gz")
    headers = for i <- 1..10_001, do: directory_header("d#{i}/")
    File.write!(many, :zlib.gzip([headers, :binary.copy(<<0>>, 1024)]))
    on_exit(fn -> File.rm(many) end)

    assert {:ok, entries} = :erl_tar.table(String.to_charlist(many), [:compressed, :verbose])
    assert Enum.frequencies_by(entries, &elem(&1, 1)) == %{directory: 10_001}

    assert {:error, [message]} = Bundle.inspect_source(many)
    assert message =~ "entries"
  end

  # One 512-byte ustar header, with the checksum field counted as eight spaces.
  defp directory_header(name) do
    # Name, mode, uid, gid, size and mtime.
    prefix = [
      String.pad_trailing(name, 100, "\0"),
      "0000755\0",
      "0000000\0",
      "0000000\0",
      "00000000000\0",
      "00000000000\0"
    ]

    # Type, link name, magic, version, owner names, device numbers, prefix and padding.
    suffix =
      <<?5, 0::size(100)-unit(8), "ustar", 0, "00", 0::size(64)-unit(8), "0000000", 0, "0000000",
        0, 0::size(167)-unit(8)>>

    sum =
      [prefix, "        ", suffix] |> IO.iodata_to_binary() |> :binary.bin_to_list() |> Enum.sum()

    [prefix, String.pad_leading(Integer.to_string(sum, 8), 6, "0"), 0, ?\s, suffix]
  end

  defp tmp(name) do
    unique = SystemsRuntime.Proc.unique_integer([:positive]) |> Integer.to_string()
    Path.join(System.tmp_dir!(), "bundle-test-#{unique}-#{name}")
  end

  # A gzip of `uncompressed_bytes` of zeros, built a MiB at a time so the
  # test never holds the uncompressed content, only the small gz.
  defp big_gzip(uncompressed_bytes) do
    z = :zlib.open()
    :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
    chunk = :binary.copy(<<0>>, 1024 * 1024)
    parts = for _ <- 1..div(uncompressed_bytes, byte_size(chunk)), do: :zlib.deflate(z, chunk)
    finish = :zlib.deflate(z, [], :finish)
    :zlib.close(z)
    IO.iodata_to_binary([parts, finish])
  end
end
