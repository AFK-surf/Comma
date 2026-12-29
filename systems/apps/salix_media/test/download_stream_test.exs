defmodule SalixMedia.DownloadStreamTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  alias SalixMedia.{HTTP, VideoGen}
  alias SalixMedia.HTTP.DownloadError

  test "streams chunks as they arrive, including a body exactly at the byte limit" do
    url = chunked_url()
    stream = VideoGen.download_stream(url, max_bytes: 6)
    refute_received {:download, _}

    assert Enum.map(stream, fn
             "abc" ->
               assert_received {:download, server}
               send(server, :send_rest)
               "abc"

             chunk ->
               chunk
           end) == ["abc", "def"]
  end

  test "raises at the first chunk over the limit without yielding it" do
    url = chunked_url()

    error =
      assert_raise DownloadError, fn ->
        Enum.each(HTTP.download_stream(url, max_bytes: 5), fn chunk ->
          assert chunk == "abc"
          assert_received {:download, server}
          send(server, :send_rest)
        end)
      end

    assert error.reason == :response_too_large
  end

  test "raises on a non-2xx response without yielding the error body" do
    url = download_url(fn conn, _opts -> send_resp(conn, 503, "unavailable") end)

    error =
      assert_raise DownloadError, fn ->
        Enum.each(HTTP.download_stream(url, []), fn chunk ->
          flunk("unexpected download chunk: #{inspect(chunk)}")
        end)
      end

    assert error.reason == {:http, 503}
  end

  defp chunked_url do
    test = self()

    plug = fn conn, _opts ->
      monitor = Process.monitor(test)
      send(test, {:download, self()})
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "abc")

      receive do
        :send_rest ->
          {:ok, conn} = chunk(conn, "def")
          conn

        {:DOWN, ^monitor, :process, ^test, _reason} ->
          conn
      end
    end

    download_url(plug)
  end

  defp download_url(plug) do
    bandit =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)
    "http://127.0.0.1:#{port}/video"
  end
end
