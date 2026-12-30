defmodule SalixWeb.Dashboard.LiveSocketAssetsTest do
  @moduledoc """
  Runs the Salix dashboard LiveSocket configuration regression suite against the
  actual Phoenix JS client bundled from `deps/phoenix`.
  """
  use SystemsClock.Case, async: true

  test "LiveSocket transport config prevents fallback lock-in and LongPoll abort storms" do
    script = Path.expand("../assets/live_socket_config.test.mjs", __DIR__)
    phoenix_mjs = Path.join(Application.app_dir(:phoenix, "priv/static"), "phoenix.mjs")

    assert File.exists?(phoenix_mjs), "expected Phoenix JS client at #{phoenix_mjs}"

    {output, status} =
      System.cmd("node", ["--test", script],
        stderr_to_stdout: true,
        env: [{"PHOENIX_MJS_PATH", phoenix_mjs}]
      )

    assert status == 0, output
  end
end
