defmodule SalixStore.IntelligentUI.VisualGrammarTest do
  use ExUnit.Case, async: true

  alias SalixStore.DynamicUIView
  alias SalixStore.IntelligentUI.Compiler

  @new_object_glyphs ~w(
    git-pr git-merge git-commit git-branch circle-dot
    file-text users message-square check-circle alert-circle
  )

  @sample_digest String.duplicate("a", 64)
  @sample_digest_b String.duplicate("b", 64)
  @sample_digest_c String.duplicate("c", 64)

  defp signed_path(digest, ext) do
    "/v1/comma/cas/ui/v1.#{digest}.#{ext}.1800000000.AbCdEfGhIjKlMnOpQrStUvWxYz012345"
  end

  describe "icon whitelist, aliases, graceful stripping, & people schema (0 new CIR nodes)" do
    test "accepts all 10 new generic object glyphs plus jira in CIR compiler and DynamicUIView" do
      for glyph <- @new_object_glyphs ++ ["jira"] do
        assert MapSet.member?(Compiler.allowed_icons(), glyph),
               "expected #{glyph} in Compiler.allowed_icons/0"

        src = """
        <UI summary="Glyph #{glyph}">
          <Surface title="Card" icon="#{glyph}">
            <List>
              <Item title="Alpha" icon="#{glyph}" />
              <Item title="Beta" icon="check" />
            </List>
          </Surface>
        </UI>
        """

        assert {:ok, cir} = Compiler.compile(src)
        assert :ok == Compiler.validate_cir(cir)

        view = %{
          "type" => "surface",
          "title" => "Card",
          "icon" => glyph,
          "children" => [%{"type" => "text", "text" => "ok"}]
        }

        assert :ok == DynamicUIView.validate(view, nil)
      end
    end

    test "normalizes icon casing & aliases and silently strips unknown icons without failing compile (Probe C)" do
      cases = [
        {"git-pull-request", "git-pr"},
        {"gcal", "calendar"},
        {"GitHub", "github"},
        {"jira", "jira"},
        {"mail", nil},
        {"activity", nil},
        {"package", nil},
        {"nonexistent-slop-icon", nil}
      ]

      for {raw_icon, expected} <- cases do
        src = """
        <UI summary="Icon #{raw_icon}">
          <Surface title="Card">
            <List>
              <Item title="A" icon="#{raw_icon}" />
              <Item title="B" />
            </List>
          </Surface>
        </UI>
        """

        assert {:ok, cir} = Compiler.compile(src)
        assert :ok == Compiler.validate_cir(cir)
        [item_a | _] = Enum.filter(cir["nodes"], &(&1["type"] == "Item"))
        assert item_a["props"]["icon"] == expected
      end

      # Stored legacy CIR with an unrecognized plain identifier icon ("mail") must still pass validate_cir
      assert {:ok, base_cir} =
               Compiler.compile(
                 ~s(<UI summary="Legacy"><Surface title="T"><List><Item title="A" /></List></Surface></UI>)
               )

      legacy_cir =
        update_in(base_cir["nodes"], fn nodes ->
          Enum.map(nodes, fn
            %{"type" => "Item"} = n -> put_in(n["props"]["icon"], "mail")
            n -> n
          end)
        end)

      assert :ok == Compiler.validate_cir(legacy_cir)
    end

    test "accepts mixed people entries: string, dynamic $expr, and {name, src?} with unified signed CAS paths (Probe A)" do
      valid_srcs = [
        signed_path(@sample_digest, "png"),
        "/cas/#{@sample_digest}.png",
        "/blobs/avatar-42.webp",
        "/media/team/lin.jpg",
        "cas:#{@sample_digest}.png",
        "https://avatars.githubusercontent.com/u/12345"
      ]

      for src_url <- valid_srcs do
        jsx = """
        <UI summary="People test">
          <Surface title="Reviewers" people={["Lin", { name: "Mei", src: "#{src_url}" }]}>
            <List>
              <Item title="PR #1" people={[{ name: "Kai", src: "#{src_url}" }, { name: "Sora" }]} />
            </List>
          </Surface>
        </UI>
        """

        assert {:ok, cir} = Compiler.compile(jsx)
        assert :ok == Compiler.validate_cir(cir)

        item = Enum.find(cir["nodes"], &(&1["type"] == "Item"))

        assert item["props"]["people"] == [
                 %{"name" => "Kai", "src" => src_url},
                 %{"name" => "Sora"}
               ]
      end

      # Probe A: dynamic $expr entries inside people arrays must remain valid
      pre = """
      const data = useData({
        issues: [{ title: "Fix crash", owner: "Lin", av: "https://avatars.githubusercontent.com/u/1" }],
        lead: "Mei"
      });
      """

      assert {:ok, cir_owner} =
               Compiler.compile("""
               <UI summary="Dynamic owner">
                 #{pre}
                 <Surface title="T" people={[data.lead]}>
                   <List each={data.issues}>
                     {(i) => <Item title={i.title} people={[i.owner]} />}
                   </List>
                 </Surface>
               </UI>
               """)

      assert :ok == Compiler.validate_cir(cir_owner)

      assert {:ok, cir_obj_name} =
               Compiler.compile("""
               <UI summary="Dynamic obj name">
                 #{pre}
                 <Surface title="T">
                   <List each={data.issues}>
                     {(i) => <Item title={i.title} people={[{ name: i.owner }]} />}
                   </List>
                 </Surface>
               </UI>
               """)

      assert :ok == Compiler.validate_cir(cir_obj_name)

      # Dynamic src inside static person object is silently stripped while preserving name
      assert {:ok, cir_dyn_src} =
               Compiler.compile("""
               <UI summary="Dynamic src stripped">
                 #{pre}
                 <Surface title="T">
                   <List each={data.issues}>
                     {(i) => <Item title={i.title} people={[{ name: i.owner, src: i.av }]} />}
                   </List>
                 </Surface>
               </UI>
               """)

      dyn_item = Enum.find(cir_dyn_src["nodes"], &(&1["type"] == "Item"))
      assert [%{"name" => %{"$expr" => _}} = person_entry] = dyn_item["props"]["people"]
      refute Map.has_key?(person_entry, "src")
    end

    test "allows valid percent-encoded & dotted https:// URLs while blocking trailing-dot IPs, single-label hosts, and relative traversal (Probe C)" do
      valid_https = [
        "https://cdn.example.com/img.png?sig=abc%2Fdef%3D1",
        "https://cdn.example.com/My%20Photo.png",
        "https://secure.gravatar.com/avatar/abc?d=https%3A%2F%2Fa.slack-edge.com%2Fx.png",
        "https://bucket.s3.amazonaws.com/a.png?X-Amz-Credential=AK%2F20261229&X-Amz-Signature=ab",
        "https://github.com/a/b/compare/v1..v2.png",
        "https://is1-ssl.mzstatic.com/image/a%20b.png"
      ]

      for url <- valid_https do
        assert {:ok, cir} =
                 Compiler.compile("""
                 <UI summary="Valid https">
                   <Surface title="T">
                     <Media src="#{url}" alt="x" />
                     <List><Item title="A" people={[{ name: "Lin", src: "#{url}" }]} /></List>
                   </Surface>
                 </UI>
                 """),
               "expected valid https URL #{url} to be accepted"

        assert :ok == Compiler.validate_cir(cir)
      end

      unsafe_srcs = [
        "/cas/../etc/passwd",
        "/v1/comma/cas/ui/a%2e%2e/b.png",
        "/cas/ui/a\\\\b.png",
        "cas:../secret",
        "cas:sha256:#{@sample_digest}.png",
        "http://avatars.githubusercontent.com/u/1",
        "javascript:alert(1)",
        "https://user:pass@cdn.example.com/a.png",
        "https://127.0.0.1/avatar.png",
        "https://127.0.0.1./avatar.png",
        "https://169.254.169.254/latest/meta-data",
        "https://169.254.169.254./latest/meta-data",
        "https://10.0.0.5/avatar.png",
        "https://localhost/avatar.png",
        "https://metadata/latest",
        "https://metadata.internal/avatar.png",
        "https://127%2e0%2e0%2e1/a.png",
        "https://127.0.0%2e1/a.png",
        "https://169.254.169%2E254/a",
        "https://127.1/a",
        "https://0177.0.0.1/a",
        "https://0x7f.0.0.1/a",
        "https://127。0。0。1/a",
        "https://１２７.0.0.1/a",
        "https://localhos%74.localdomain/a"
      ]

      for bad_src <- unsafe_srcs do
        # On Media.src, unsafe URLs must still be hard-rejected
        media_jsx = """
        <UI summary="Unsafe media">
          <Surface title="Card">
            <Media src="#{bad_src}" alt="x" />
          </Surface>
        </UI>
        """

        assert {:error, "props", _, _} = Compiler.compile(media_jsx),
               "expected unsafe Media src #{inspect(bad_src)} to be rejected"

        # On people[].src, unsafe URLs are silently stripped while preserving name (never crash card)
        people_jsx = """
        <UI summary="Unsafe people src">
          <Surface title="Card">
            <List>
              <Item title="Row" people={[{ name: "Lin", src: "#{bad_src}" }]} />
            </List>
          </Surface>
        </UI>
        """

        assert {:ok, cir} = Compiler.compile(people_jsx),
               "expected unsafe people src #{inspect(bad_src)} to sanitize without crashing card"

        item = Enum.find(cir["nodes"], &(&1["type"] == "Item"))
        assert item["props"]["people"] == [%{"name" => "Lin"}]
      end
    end

    test "silently sanitizes nil/empty/unsafe person src across data, assignees, owner, state, and streaming without crashing card (Probes N2 & N3)" do
      bad = "http://169.254.169.254/latest"

      for {label, src} <- [
            {"data people",
             ~s|<UI summary="s">const data = useData({ prs: [{ title: "x", people: [{ name: "L", src: "#{bad}" }, { name: "M", src: null }, { name: "K", src: "" }] }] }); <Surface title="T"><List each={data.prs}>{(i) => <Item title={i.title} people={i.people} />}</List></Surface></UI>|},
            {"data assignees",
             ~s|<UI summary="s">const data = useData({ prs: [{ title: "x", assignees: [{ name: "L", src: "https://10.0.0.5/a.png" }] }] }); <Surface title="T"><List each={data.prs}>{(i) => <Item title={i.title} people={i.assignees} />}</List></Surface></UI>|},
            {"data owner",
             ~s|<UI summary="s">const data = useData({ prs: [{ title: "x", owner: { name: "L", src: "#{bad}" } }] }); <Surface title="T"><List each={data.prs}>{(i) => <Item title={i.title} people={[i.owner]} />}</List></Surface></UI>|},
            {"state people",
             ~s|<UI summary="s">const [p, setP] = useState([{ name: "L", src: "#{bad}" }]); <Surface title="T" people={p}><Text>x</Text></Surface></UI>|},
            {"static null/empty",
             ~s|<UI summary="s"><Surface title="T"><List><Item title="a" people={[{ name: "Lin", src: null }, { name: "Mei", src: "" }]} /></List></Surface></UI>|}
          ] do
        assert {:ok, cir} = Compiler.compile(src), "expected #{label} to compile cleanly"
        assert :ok == Compiler.validate_cir(cir)
        encoded = Jason.encode!(cir)
        refute String.contains?(encoded, [bad, "10.0.0.5"]), "#{label} leaked unsafe src"
      end

      # Streaming unclosed frame also strips unsafe people[].src
      unclosed =
        ~s(<UI summary="s"><Surface title="T"><List><Item title="A" people={[{ name: "L", src: "https://169.254.169.254/x" }]} />)

      assert {:ok, stream_cir} = Compiler.compile_stream_checked(unclosed)
      item = Enum.find(stream_cir["nodes"], &(&1["type"] == "Item"))
      assert item["props"]["people"] == [%{"name" => "L"}]

      # Depth > 16 fails closed
      deep =
        Enum.reduce(1..18, %{"people" => [%{"name" => "x", "src" => bad}]}, fn _, a ->
          %{"k" => a}
        end)

      assert {:error, :depth_exceeded} = Compiler.sanitize_person_srcs(deep)
      assert {:error, "data", _, _} = Compiler.validate_data_people_srcs(deep)
    end

    test "rejects malformed people entries (extra keys, empty name, >12 entries)" do
      extra_key = """
      <UI summary="Extra key">
        <Surface title="Card">
          <List>
            <Item title="Row" people={[{ name: "Lin", role: "admin" }]} />
          </List>
        </Surface>
      </UI>
      """

      assert {:error, "props", reason, _} = Compiler.compile(extra_key)
      assert reason =~ "only permits `name` and optional `src`"

      too_many = Enum.map_join(1..13, ", ", &"\"User #{&1}\"")

      over_cap = """
      <UI summary="Over cap">
        <Surface title="Card" people={[#{too_many}]}>
          <Text>Too many</Text>
        </Surface>
      </UI>
      """

      assert {:error, "props", _, _} = Compiler.compile(over_cap)
    end
  end

  describe "true O(n) anti-slop canonicalization semantics (Probe D & root/nested probes)" do
    defp list_jsx(icon, a \\ "A", b \\ "B") do
      ~s(<List><Item icon="#{icon}" title="#{a}" /><Item icon="#{icon}" title="#{b}" /></List>)
    end

    test "hoists uniform static Item icon to unset Surface header and strips repeated row icons" do
      src = """
      <UI summary="Uniform row icons">
        <Surface title="Open PRs">
          <List>
            <Item icon="git-pr" title="#401 Fix compiler" status="active" people={["Lin"]} />
            <Item icon="git-pr" title="#402 Add CAS media" status="waiting" people={["Mei"]} />
            <Item icon="git-pr" title="#403 Clean prompt" status="done" people={["Kai"]} />
          </List>
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src)
      surface = Enum.at(cir["nodes"], cir["root"])
      assert surface["props"]["icon"] == "git-pr"
      assert cir["icon"] == "git-pr"

      for item <- Enum.filter(cir["nodes"], &(&1["type"] == "Item")) do
        refute Map.has_key?(item["props"], "icon")
      end
    end

    test "strips row icons when Surface already has the exact same icon, but preserves row icons when Surface has a different icon" do
      same_icon = """
      <UI summary="Same header icon">
        <Surface title="Open PRs" icon="git-pr">
          #{list_jsx("git-pr")}
        </Surface>
      </UI>
      """

      assert {:ok, cir_same} = Compiler.compile(same_icon)
      assert Enum.at(cir_same["nodes"], cir_same["root"])["props"]["icon"] == "git-pr"

      for item <- Enum.filter(cir_same["nodes"], &(&1["type"] == "Item")) do
        refute Map.has_key?(item["props"], "icon")
      end

      diff_icon = """
      <UI summary="Different header icon">
        <Surface title="Open PRs" icon="github">
          #{list_jsx("git-pr")}
        </Surface>
      </UI>
      """

      assert {:ok, cir_diff} = Compiler.compile(diff_icon)
      assert Enum.at(cir_diff["nodes"], cir_diff["root"])["props"]["icon"] == "github"

      assert Enum.map(
               Enum.filter(cir_diff["nodes"], &(&1["type"] == "Item")),
               & &1["props"]["icon"]
             ) == ["git-pr", "git-pr"]
    end

    test "D1/D2/D8: preserves row icons when multiple Lists, Tabs, or Match branches under one Surface use different icons" do
      # D1: two sibling Lists with different uniform icons
      d1 = """
      <UI summary="D1">
        <Surface title="Today">
          <Stack>
            #{list_jsx("calendar", "Standup", "1:1")}
            #{list_jsx("github", "PR 1", "PR 2")}
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, cir1} = Compiler.compile(d1)
      refute Map.has_key?(Enum.at(cir1["nodes"], cir1["root"])["props"], "icon")

      assert Enum.map(Enum.filter(cir1["nodes"], &(&1["type"] == "Item")), & &1["props"]["icon"]) ==
               ["calendar", "calendar", "github", "github"]

      # D2: Tabs with git-pr and git-merge
      d2 = """
      <UI summary="D2">
        const [t, setT] = useState("o");
        <Surface title="PRs">
          <Tabs bind="t">
            <Tab id="o" label="Open">#{list_jsx("git-pr", "o1", "o2")}</Tab>
            <Tab id="m" label="Merged">#{list_jsx("git-merge", "m1", "m2")}</Tab>
          </Tabs>
        </Surface>
      </UI>
      """

      assert {:ok, cir2} = Compiler.compile(d2)
      refute Map.has_key?(Enum.at(cir2["nodes"], cir2["root"])["props"], "icon")

      assert Enum.map(Enum.filter(cir2["nodes"], &(&1["type"] == "Item")), & &1["props"]["icon"]) ==
               ["git-pr", "git-pr", "git-merge", "git-merge"]

      # D8: Match cases with calendar vs github
      d8 = """
      <UI summary="D8">
        <Surface title="T">
          <Match
            regular={<Text>1</Text>}
            large={#{list_jsx("calendar", "a", "b")}}
            expanded={<Stack>#{list_jsx("github", "c", "d")}</Stack>}
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir8} = Compiler.compile(d8)
      refute Map.has_key?(Enum.at(cir8["nodes"], cir8["root"])["props"], "icon")

      assert Enum.map(Enum.filter(cir8["nodes"], &(&1["type"] == "Item")), & &1["props"]["icon"]) ==
               ["calendar", "calendar", "github", "github"]
    end

    test "D3/D4/D5/D6/D7: no-Surface root preserves icons, nested Surfaces hoist independently, 1-row each preserves icon, invalid icon never hoists" do
      # D3: root Stack / root List without Surface -> keep all icons
      for root <- [list_jsx("git-pr"), "<Stack>#{list_jsx("git-pr")}</Stack>"] do
        assert {:ok, cir} = Compiler.compile("<UI summary=\"D3\">#{root}</UI>")
        assert is_nil(cir["icon"])

        assert Enum.map(Enum.filter(cir["nodes"], &(&1["type"] == "Item")), & &1["props"]["icon"]) ==
                 ["git-pr", "git-pr"]
      end

      # D4: nested Surfaces hoist independently
      d4 = """
      <UI summary="D4">
        <Surface title="Dash">
          <Stack>
            <Surface title="In1">#{list_jsx("git-pr", "a", "b")}</Surface>
            <Surface title="In2">#{list_jsx("bell", "c", "d")}</Surface>
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, cir4} = Compiler.compile(d4)
      surfaces = Enum.filter(cir4["nodes"], &(&1["type"] == "Surface"))

      assert Map.new(surfaces, &{&1["props"]["title"], &1["props"]["icon"]}) ==
               %{"Dash" => nil, "In1" => "git-pr", "In2" => "bell"}

      assert Enum.all?(
               Enum.filter(cir4["nodes"], &(&1["type"] == "Item")),
               &(not Map.has_key?(&1["props"], "icon"))
             )

      # D5: List each backed by single-row static data preserves Item icon
      d5 = """
      <UI summary="D5">
        const data = useData({ a: [{ t: "only one row" }] });
        <Surface title="T">
          <List each={data.a}>
            {(i) => <Item icon="github" title={i.t} />}
          </List>
        </Surface>
      </UI>
      """

      assert {:ok, cir5} = Compiler.compile(d5)
      refute Map.has_key?(Enum.at(cir5["nodes"], cir5["root"])["props"], "icon")
      assert Enum.find(cir5["nodes"], &(&1["type"] == "Item"))["props"]["icon"] == "github"

      # D6: uniform invalid icon is silently stripped BEFORE canonicalization (never hoisted)
      d6 = "<UI summary=\"D6\"><Surface title=\"T\">#{list_jsx("nope", "a", "b")}</Surface></UI>"
      assert {:ok, cir6} = Compiler.compile(d6)
      refute Map.has_key?(Enum.at(cir6["nodes"], cir6["root"])["props"], "icon")
      assert is_nil(cir6["icon"])

      # D7: unknown meta icon ("activity") is stripped so valid list icon hoists cleanly
      d7 =
        "<UI title=\"X\" icon=\"activity\" summary=\"D7\"><Surface title=\"T\">#{list_jsx("git-pr", "a", "b")}</Surface></UI>"

      assert {:ok, cir7} = Compiler.compile(d7)
      assert Enum.at(cir7["nodes"], cir7["root"])["props"]["icon"] == "git-pr"
      assert cir7["icon"] == "git-pr"

      # N1 / extra.exs: dynamic Surface icon={data.brand} must NEVER be overwritten or strip row icons
      dyn_surface = """
      <UI summary="Dynamic header">
        const data = useData({ brand: "github" });
        <Surface title="T" icon={data.brand}>
          #{list_jsx("git-pr", "a", "b")}
        </Surface>
      </UI>
      """

      assert {:ok, cir_dyn_s} = Compiler.compile(dyn_surface)
      assert %{"$expr" => _} = Enum.at(cir_dyn_s["nodes"], cir_dyn_s["root"])["props"]["icon"]

      assert Enum.map(
               Enum.filter(cir_dyn_s["nodes"], &(&1["type"] == "Item")),
               & &1["props"]["icon"]
             ) == ["git-pr", "git-pr"]

      # extra.exs: filtered List each (unknown runtime length) conservatively preserves row icons
      filtered_each = """
      <UI summary="Filtered each">
        const data = useData({ rows: [{ title: "a", ok: true }, { title: "b", ok: false }] });
        <Surface title="T">
          <List each={data.rows.filter(i => i.ok)}>
            {(i) => <Item icon="git-pr" title={i.title} />}
          </List>
        </Surface>
      </UI>
      """

      assert {:ok, cir_filt} = Compiler.compile(filtered_each)
      refute Map.has_key?(Enum.at(cir_filt["nodes"], cir_filt["root"])["props"], "icon")
      assert Enum.find(cir_filt["nodes"], &(&1["type"] == "Item"))["props"]["icon"] == "git-pr"
    end
  end

  describe "5 unknown-MCP blind tests (generalized visual grammar + Home widget budget)" do
    test "blind test 1: GitHub PR list with unified signed CAS avatars and anti-slop icon restraint" do
      avatar_a = signed_path(@sample_digest, "png")
      avatar_b = signed_path(@sample_digest_b, "webp")

      src = """
      <UI title="Pull Requests" source="mcp.vcs">
        const data = useData({ openCount: 3, ciPassing: 2 });
        <Surface title="Pull Requests" meta="3 open">
          <Match
            regular={
              <Stack gap="xs">
                <Metric label="Open PRs" value={data.openCount} />
                <Text muted={true}>2 checks passing</Text>
              </Stack>
            }
            large={
              <List>
                <Item icon="git-pr" title="#812 Harden CAS media" status="done" meta="12m" people={[{ name: "Lin", src: "#{avatar_a}" }]} />
                <Item icon="git-pr" title="#815 Compiler restraint" status="active" meta="28m" people={[{ name: "Mei", src: "#{avatar_b}" }]} />
                <Item icon="git-pr" title="#819 Prompt budget" status="waiting" meta="1h" people={["Kai"]} />
              </List>
            }
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src, home_widget: true)
      assert :ok == Compiler.validate_cir(cir, home_widget: true)

      surface = Enum.at(cir["nodes"], cir["root"])
      assert surface["props"]["icon"] == "git-pr"
      items = Enum.filter(cir["nodes"], &(&1["type"] == "Item"))
      assert length(items) == 3
      assert Enum.all?(items, &(not Map.has_key?(&1["props"], "icon")))
    end

    test "blind test 2: Linear Sprint tracker with Tabs, Progress, and uniform List each canonicalization" do
      src = """
      <UI title="Cycle 14" source="mcp.tracker">
        const data = useData({
          done: 14,
          total: 20,
          active: [
            { title: "TRI-104 Offline queue", status: "active", people: ["Lin"] },
            { title: "TRI-109 Sync retry", status: "waiting", people: ["Mei"] }
          ],
          blocked: [
            { title: "TRI-112 Cert rotation", status: "failed", people: ["Sora"] },
            { title: "TRI-118 Webhook retry", status: "failed", people: ["Kai"] }
          ]
        });
        const [tab, setTab] = useState("active");
        <Surface title="Cycle 14" meta="14/20 done">
          <Match
            regular={
              <Stack gap="xs">
                <Metric label="Done" value={data.done} unit="/20" />
                <Progress value={data.done} max={data.total} tone="success" />
              </Stack>
            }
            expanded={
              <Stack gap="sm">
                <Progress label="Sprint progress" value={data.done} max={data.total} tone="brand" />
                <Tabs bind="tab">
                  <Tab id="active" label="Active" badge="2">
                    <List each={data.active}>
                      {(issue) => <Item icon="circle-dot" title={issue.title} status={issue.status} people={issue.people} />}
                    </List>
                  </Tab>
                  <Tab id="blocked" label="Blocked" badge="2">
                    <List each={data.blocked}>
                      {(issue) => <Item icon="circle-dot" title={issue.title} status={issue.status} people={issue.people} />}
                    </List>
                  </Tab>
                </Tabs>
              </Stack>
            }
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src, home_widget: true)
      assert :ok == Compiler.validate_cir(cir, home_widget: true)

      surface = Enum.at(cir["nodes"], cir["root"])
      assert surface["props"]["icon"] == "circle-dot"

      assert Enum.all?(
               Enum.filter(cir["nodes"], &(&1["type"] == "Item")),
               &(not Map.has_key?(&1["props"], "icon"))
             )
    end

    test "blind test 3: Sentry incident alerts preserving distinct alert-circle vs check-circle icons" do
      src = """
      <UI title="Error Triage" source="mcp.observability">
        const data = useData({ unresolved: 2, p95: 184 });
        <Surface title="Error Triage" meta="us-west">
          <Match
            regular={
              <Stack gap="xs">
                <Metric label="Unresolved" value={data.unresolved} tone="error" />
                <Metric label="p95" value={data.p95} unit="ms" />
              </Stack>
            }
            large={
              <List>
                <Item icon="alert-circle" title="DB pool timeout" tone="error" meta="42 events" />
                <Item icon="alert-circle" title="Webhook 502 spike" tone="warning" meta="9 events" />
                <Item icon="check-circle" title="Auth token race" tone="success" meta="resolved" />
              </List>
            }
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src, home_widget: true)
      assert :ok == Compiler.validate_cir(cir, home_widget: true)

      item_icons =
        cir["nodes"]
        |> Enum.filter(&(&1["type"] == "Item"))
        |> Enum.map(& &1["props"]["icon"])

      assert item_icons == ["alert-circle", "alert-circle", "check-circle"]
    end

    test "blind test 4: Stripe revenue pulse with Metric, Chart, and segmented Progress" do
      src = """
      <UI title="Revenue Pulse" source="mcp.payments">
        const data = useData({
          mrr: "48.2k",
          labels: ["Mon", "Tue", "Wed", "Thu", "Fri"],
          values: [6.1, 7.4, 6.8, 8.9, 9.5]
        });
        <Surface title="Revenue Pulse" icon="stripe" meta="MTD">
          <Match
            regular={
              <Stack gap="xs">
                <Metric label="MRR" value={data.mrr} unit="$" />
                <Chart chart="line" labels={data.labels} values={data.values} highlight="Fri" />
              </Stack>
            }
            large={
              <Stack gap="sm">
                <Grid cols={2} gap="sm">
                  <Metric label="MRR" value={data.mrr} unit="$" delta={{ value: "+11.4%", direction: "up", good: true }} />
                  <Chart chart="bar" labels={data.labels} values={data.values} unit="k" />
                </Grid>
                <Progress
                  label="Plan Mix"
                  max={100}
                  segments={[
                    { label: "Pro", value: 64, tone: "brand" },
                    { label: "Team", value: 28, tone: "success" },
                    { label: "Usage", value: 8, tone: "neutral" }
                  ]}
                />
              </Stack>
            }
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src, home_widget: true)
      assert :ok == Compiler.validate_cir(cir, home_widget: true)
      assert cir["summary"] =~ "Revenue Pulse"
    end

    test "blind test 5: Meeting schedule & Notion docs with users/file-text/message-square glyphs and stable cas: avatars" do
      src = """
      <UI title="Today Brief" source="mcp.workspace">
        const data = useData({ nextAt: "14:00", docsUpdated: 3 });
        <Surface title="Today Brief" icon="calendar">
          <Match
            regular={
              <Stack gap="xs">
                <Metric label="Next" value={data.nextAt} />
                <Text muted={true}>Design Review</Text>
              </Stack>
            }
            large={
              <Stack gap="sm">
                <List marker="bar">
                  <Item
                    lead="14:00"
                    icon="users"
                    title="Design Review"
                    meta="30m"
                    people={[{ name: "Alex", src: "cas:#{@sample_digest_c}.png" }, "Sam"]}
                  />
                  <Item
                    lead="15:30"
                    icon="file-text"
                    title="Q1 Spec Draft"
                    meta="updated"
                    people={["Lin"]}
                  />
                  <Item
                    lead="17:00"
                    icon="message-square"
                    title="Customer Feedback Sync"
                    meta="4 notes"
                    people={["Mei", "Kai"]}
                  />
                </List>
              </Stack>
            }
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src, home_widget: true)
      assert :ok == Compiler.validate_cir(cir, home_widget: true)

      items = Enum.filter(cir["nodes"], &(&1["type"] == "Item"))
      assert Enum.map(items, & &1["props"]["icon"]) == ["users", "file-text", "message-square"]
    end
  end

  describe "R4 regressions: deep exprs, legacy null src, and business src tokens" do
    test "compiles 17-term &&/+ chains and 15-branch ternaries without hitting data depth cap" do
      and_chain = Enum.map_join(1..17, " && ", fn i -> "data.f#{i}" end)
      add_chain = Enum.map_join(1..17, " + ", fn i -> "data.n#{i}" end)

      ternary =
        Enum.reduce(15..1//-1, "\"fallback\"", fn i, acc ->
          "data.k == #{i} ? \"v#{i}\" : #{acc}"
        end)

      data =
        Map.merge(
          %{"k" => 7},
          Map.new(1..17, fn i -> {"f#{i}", true} end)
          |> Map.merge(Map.new(1..17, fn i -> {"n#{i}", 1} end))
        )

      jsx = """
      <UI summary="Deep exprs">
        <Surface title="Metrics">
          <Item title={#{ternary}} subtitle={#{and_chain} ? "all-on" : "off"} meta={#{add_chain}} />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(jsx, data: data)
      assert :ok == Compiler.validate_cir(cir)
    end

    test "preserves ordinary non-URL business fields like {name: Google, src: organic}" do
      jsx =
        ~s|<UI summary="Traffic"><Surface title="Sources"><List each={data.channels}>{(c) => <Item title={c.name} subtitle={c.src} />}</List></Surface></UI>|

      data = %{
        "channels" => [
          %{"name" => "Google", "src" => "organic"},
          %{"name" => "Newsletter", "src" => "email_digest"},
          %{"name" => "Evil", "src" => "javascript:alert(1)"},
          %{"name" => "Empty", "src" => nil}
        ]
      }

      assert {:ok, cir} = Compiler.compile(jsx, data: data)
      assert :ok == Compiler.validate_cir(cir)

      assert cir["data"]["channels"] == [
               %{"name" => "Google", "src" => "organic"},
               %{"name" => "Newsletter", "src" => "email_digest"},
               %{"name" => "Evil"},
               %{"name" => "Empty"}
             ]
    end

    test "register_ui_view accepts legacy CIR cards containing {name, src: nil} by sanitizing before validation" do
      jsx = ~s|<UI summary="Legacy"><Surface title="Team"><Item title="On-call" /></Surface></UI>|
      assert {:ok, cir} = Compiler.compile(jsx)

      legacy_cir =
        put_in(cir["data"], %{
          "assignees" => [
            %{"name" => "Lin", "src" => nil},
            %{"name" => "Google", "src" => "organic"}
          ]
        })

      workspace_id = SalixStore.Ids.new_tenant_id()
      ui_ref = SystemsRuntime.Proc.uuid()

      assert :ok =
               SalixStore.HomeWidgets.register_ui_view(workspace_id, ui_ref, legacy_cir)

      assert {:ok, view_payload} = SalixStore.HomeWidgets.get_ui_view(workspace_id, ui_ref)

      assert view_payload["data"]["assignees"] == [
               %{"name" => "Lin"},
               %{"name" => "Google", "src" => "organic"}
             ]
    end

    test "strictly strips non-URL src tokens like avatar.png and organic on static Item/Surface people props" do
      jsx =
        ~s|<UI summary="Avatars"><Surface title="Team" people={[{name: "Lin", src: "organic"}]}><Item title="On-call" people={[{name: "Lin", src: "avatar.png"}]} /></Surface></UI>|

      assert {:ok, cir} = Compiler.compile(jsx)
      assert :ok == Compiler.validate_cir(cir)

      surface = Enum.find(cir["nodes"], &(&1["type"] == "Surface"))
      item = Enum.find(cir["nodes"], &(&1["type"] == "Item"))
      assert surface["props"]["people"] == [%{"name" => "Lin"}]
      assert item["props"]["people"] == [%{"name" => "Lin"}]
    end
  end
end
