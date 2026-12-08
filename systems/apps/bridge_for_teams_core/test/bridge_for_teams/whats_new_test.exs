defmodule BridgeForTeams.WhatsNewTest do
  use BridgeForTeams.DataCase, async: true

  import Ecto.Query

  alias BridgeForTeams.Schema.DashboardVersion
  alias BridgeForTeams.WhatsNew

  @moduletag :tmp_dir

  defmodule Model do
    @moduledoc false
    @behaviour BridgeForTeams.WhatsNew.Model

    @impl true
    def write(_version, changes) do
      Process.put(:changes, changes)
      Process.get(:answer)
    end
  end

  defp text(en, zh), do: %{"en" => en, "zh_Hans" => zh}

  defp answer(items),
    do: {:ok, %{"title" => text("Export usage", "导出用量"), "items" => items}}

  defp deploy(dir, files) do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    for {name, content} <- files, do: File.write!(Path.join(dir, name), content)
    WhatsNew.write_current(Model, dir)
  end

  test "a new version is told in both languages from its code changes", %{tmp_dir: dir} do
    Process.put(:answer, answer([text("You can export usage.", "现在可以导出用量。")]))

    # The first version has nothing to compare with.
    assert :ok = deploy(dir, %{"messages.ts" => "a: 1,\nold: 2,\n"})
    refute Process.delete(:changes)
    assert WhatsNew.list("en") == []

    assert :ok = deploy(dir, %{"messages.ts" => "a: 1,\nexportUsage: 3,\n", "mockApi.ts" => "x"})
    assert Process.delete(:changes) == "=== messages.ts\n- old: 2,\n+ exportUsage: 3,\n\n"

    assert [%{"id" => id, "title" => "Export usage", "items" => ["You can export usage."]}] =
             WhatsNew.list("en")

    assert [%{"id" => ^id, "title" => "导出用量", "items" => ["现在可以导出用量。"]}] =
             WhatsNew.list("zh_Hans")

    # The same version again, and a rollback to the one before, write nothing.
    assert :ok = deploy(dir, %{"messages.ts" => "a: 1,\nexportUsage: 3,\n"})
    assert :ok = deploy(dir, %{"messages.ts" => "a: 1,\nold: 2,\n"})
    refute Process.delete(:changes)
    assert length(WhatsNew.list("en")) == 1
  end

  test "a version with nothing to see gets no entry", %{tmp_dir: dir} do
    Process.put(:answer, {:ok, %{"items" => []}})
    assert :ok = deploy(dir, %{"a.ts" => "1"})
    assert :ok = deploy(dir, %{"a.ts" => "2"})
    assert WhatsNew.list("en") == []
  end

  test "items that name internals are left out", %{tmp_dir: dir} do
    Process.put(
      :answer,
      answer([
        text("Salix now caches usage_rows.", "缓存更快。"),
        text("You can export usage.", "现在可以导出用量。")
      ])
    )

    assert :ok = deploy(dir, %{"a.ts" => "1"})
    assert :ok = deploy(dir, %{"a.ts" => "2"})
    assert [%{"items" => ["You can export usage."]}] = WhatsNew.list("en")
  end

  test "a failed version is held, retried a bounded number of times, and told with the next one",
       %{tmp_dir: dir} do
    assert :ok = deploy(dir, %{"a.ts" => "one"})

    Process.put(:answer, {:error, :model_unavailable})
    assert {:error, :model_unavailable} = deploy(dir, %{"a.ts" => "two"})
    # Another node, or a later read, does not write while the claim holds.
    assert :busy = deploy(dir, %{"a.ts" => "two"})

    for _ <- 1..2 do
      expire_claim()
      assert {:error, :model_unavailable} = deploy(dir, %{"a.ts" => "two"})
    end

    expire_claim()
    assert :busy = deploy(dir, %{"a.ts" => "two"})

    Process.put(:answer, answer([text("You can export usage.", "现在可以导出用量。")]))
    assert :ok = deploy(dir, %{"a.ts" => "three"})
    assert Process.get(:changes) == "=== a.ts\n- one\n+ three\n\n"
    assert [%{"title" => "Export usage"}] = WhatsNew.list("en")
  end

  defp expire_claim do
    Repo.update_all(from(v in DashboardVersion, where: is_nil(v.finished_at)),
      set: [claimed_at: ~U[2020-01-01 00:00:00.000000Z]]
    )
  end
end
