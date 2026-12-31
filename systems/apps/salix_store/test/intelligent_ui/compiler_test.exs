defmodule SalixStore.IntelligentUI.CompilerTest do
  use ExUnit.Case, async: true

  alias SalixStore.DynamicUIView
  alias SalixStore.IntelligentUI.Compiler
  alias SalixStore.IntelligentUI.Scanner

  describe "CIR v1 wire protocol parity (PR 1 cir.ts / cirVm.ts)" do
    test "compiles full L1 JSX with PascalCase nodes, compact array exprs, handlers, List.each, Match.cases, and Svg.props.shapes" do
      src = """
      <UI title="Server Monitor" icon="activity" source="edge-eu">
        const data = useData({
          host: "pvg-edge-01",
          cpu: 42,
          services: [
            { name: "Gateway", latency: 12, ok: true },
            { name: "Billing", latency: 48, ok: false }
          ]
        });
        const [q, setQ] = useState("", { persist: false });
        const [count, setCount] = useState(1);
        const [open, setOpen] = useState(false);
        const now = useClock("1s");
        const filtered = data.services.filter(s => s.name.toLowerCase().includes(q.trim().toLowerCase()));
        const isHot = data.cpu > 40;
        return (
          <Surface tone="neutral" density="compact">
            <Stack gap="sm">
              <Row justify="between" align="center">
                <Metric label="CPU" value={data.cpu} unit="%" />
                <Badge tone={isHot ? "warning" : "success"} label={isHot ? "HOT" : "OK"} />
              </Row>
              <Grid columns={2} gap="sm">
                <Text role="body">Host: {data.host} ({count})</Text>
                <Clock label="Updated" showSeconds={true} />
              </Grid>
              <Svg viewBox="0 0 24 24" ariaLabel="Ring">
                <G transform="translate(1 2)">
                  <Path d="M12 2 L22 22 L2 22 Z" fill="#205bff" darkFill="#60a5fa" stroke="none" fillRule="evenodd" />
                  <Circle cx={12} cy={12} r={4} fill="brand" />
                </G>
              </Svg>
              <Input bind="q" placeholder="Search..." clearable={true} onChange={(v) => setQ(v)} />
              <List each={filtered}>
                {(item, idx) => <Item title={item.name} meta={concat(item.latency, " ms #", idx)} />}
              </List>
              <Match
                regular={<Text>Compact</Text>}
                expanded={<LinkCard title="Docs" href="https://example.com/docs" detail="API" />}
              />
              <Row gap="sm">
                <Button label="+1" variant="primary" onPress={() => setCount(count + 1)} />
                <Button label="Toggle" onPress={() => setOpen(!open)} />
                <Button label="Copy" onPress={() => copy(data.host)} />
                <Button label="Ask" onPress={() => request(concat("Inspect ", data.host))} />
              </Row>
            </Stack>
          </Surface>
        );
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src)
      assert cir["version"] == 6
      assert cir["format"] == "cir/1"
      assert cir["clock"] == "1s"
      assert cir["streaming"] == false
      assert cir["title"] == "Server Monitor"
      assert cir["source"] == "edge-eu"
      assert cir["data"]["host"] == "pvg-edge-01"

      # P0-2: meaningful data-carrying summary (not bare title!)
      assert cir["summary"] =~ "Server Monitor"
      assert cir["summary"] =~ "CPU: 42%"

      # Authoritative level
      assert DynamicUIView.level(cir) == 6
      assert :ok == Compiler.validate_cir(cir)

      # All node types are PascalCase
      types = Enum.map(cir["nodes"], & &1["type"])
      assert "Surface" in types
      assert "Stack" in types
      assert "Grid" in types
      assert "Svg" in types
      assert "List" in types
      assert "Item" in types
      assert "Match" in types
      assert "Button" in types
      refute Enum.any?(types, &(&1 in ["surface", "stack", "link_card", "Path", "Circle", "G"]))

      # Grid `columns` normalized to `cols`
      grid = Enum.find(cir["nodes"], &(&1["type"] == "Grid"))
      assert grid["props"]["cols"] == 2
      refute Map.has_key?(grid["props"], "columns")

      # Svg shapes compiled into props.shapes
      svg = Enum.find(cir["nodes"], &(&1["type"] == "Svg"))

      assert [
               %{
                 "type" => "G",
                 "children" => [
                   %{"type" => "Path", "fillRule" => "evenodd"},
                   %{"type" => "Circle", "r" => 4}
                 ]
               }
             ] =
               svg["props"]["shapes"]

      # List uses each: { listExpr, templateNode }
      list = Enum.find(cir["nodes"], &(&1["type"] == "List"))
      assert is_integer(list["each"]["listExpr"])
      assert is_integer(list["each"]["templateNode"])

      # Match uses cases
      match_node = Enum.find(cir["nodes"], &(&1["type"] == "Match"))
      assert is_integer(match_node["cases"]["regular"])
      assert is_integer(match_node["cases"]["expanded"])

      # Handlers use compact op arrays & numeric inc / toggle / copy / request / event
      assert Enum.any?(cir["handlers"], fn
               [["inc", "count", expr_id]] when is_integer(expr_id) ->
                 Enum.at(cir["exprs"], expr_id) == 1

               _ ->
                 false
             end)

      assert Enum.any?(cir["handlers"], &(&1 == [["toggle", "open"]]))
      assert Enum.any?(cir["handlers"], fn [[op | _]] -> op == "copy" end)
      assert Enum.any?(cir["handlers"], fn [[op | _]] -> op == "request" end)
      assert Enum.any?(cir["exprs"], &(&1 == ["env", "event"]))
    end

    test "numeric-only inc optimization: string setA(a + 'y') stays set, never inc" do
      src = """
      <UI summary="String concat setter">
        const [a, setA] = useState("x");
        const [n, setN] = useState(0);
        <Surface>
          <Button label="Append" onPress={() => setA(a + "y")} />
          <Button label="Inc" onPress={() => setN(n + 2)} />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src)

      assert Enum.any?(cir["handlers"], fn
               [[op, "a", _]] -> op == "set"
               _ -> false
             end)

      refute Enum.any?(cir["handlers"], fn
               [[op, "a" | _]] -> op == "inc"
               _ -> false
             end)

      assert Enum.any?(cir["handlers"], fn
               [["inc", "n", expr_id]] when is_integer(expr_id) ->
                 Enum.at(cir["exprs"], expr_id) == 2

               _ ->
                 false
             end)
    end

    test "supports zero-arg useData(), unicode \\uXXXX, scientific notation, template escapes, and rejects duplicate decls" do
      src = """
      <UI summary="Syntax features">
        const data = useData();
        const label = `\\u4e2d\\u6587 \\$100 ${data.v}`;
        <Surface>
          <Metric label={label} value={1.5e-2} />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(src, data: %{"v" => "ok"})
      assert cir["data"] == %{"v" => "ok"}
      assert Enum.any?(cir["exprs"], &(&1 == ["concat", "中文 $100 ", ["data", "v"]]))
      metric = Enum.find(cir["nodes"], &(&1["type"] == "Metric"))
      assert metric["props"]["value"] == 0.015

      dup = """
      <UI summary="Dup">
        const x = 1;
        const x = 2;
        <Surface><Text>{x}</Text></Surface>
      </UI>
      """

      assert {:error, "code", reason, _} = Compiler.compile(dup)
      assert reason =~ "Duplicate declaration"
    end

    test "rejects nested lambdas, strict EOF, and trailing content" do
      nested = """
      <UI summary="Nested">
        const data = useData({ groups: [[1, 2]] });
        const bad = data.groups.map(g => g.filter(x => x > 1));
        <Surface><Text>{len(bad)}</Text></Surface>
      </UI>
      """

      assert {:error, "exprs", reason, _} = Compiler.compile(nested)
      assert reason =~ "Nested lambda"

      assert {:error, "code", _, _} = Compiler.compile("<UI ")

      assert {:error, "code", _, _} =
               Compiler.compile("<Surface><Text>Hi</Text></Surface> trailing garbage")
    end
  end

  describe "P0-4: O(N) path chains and O(N) topological $size evaluation" do
    test "16-segment data path compiles to one expr; 17-segment path is rejected" do
      ok_path = Enum.map_join(1..16, ".", &"k#{&1}")
      bad_path = Enum.map_join(1..17, ".", &"k#{&1}")

      assert {:ok, cir} =
               Compiler.compile("""
               <UI summary="Deep path">
                 const data = useData({});
                 <Surface><Text>{data.#{ok_path}}</Text></Surface>
               </UI>
               """)

      assert length(cir["exprs"]) == 1
      assert hd(cir["exprs"]) == ["data" | Enum.map(1..16, &"k#{&1}")]

      assert {:error, "exprs", reason, _} =
               Compiler.compile("""
               <UI summary="Too deep">
                 const data = useData({});
                 <Surface><Text>{data.#{bad_path}}</Text></Surface>
               </UI>
               """)

      assert reason =~ "16"
    end

    test "10-level $size DAG evaluates in O(N) without exponential blowup, and 30-level DAG is rejected by VM depth cap" do
      decls_10 =
        ["const a0 = $size == \"regular\";"] ++
          Enum.map(1..10, fn i -> "const a#{i} = a#{i - 1} && a#{i - 1};" end)

      src_10 = """
      <UI summary="DAG budget">
        #{Enum.join(decls_10, "\n  ")}
        <Surface>
          <Metric when={a10} label="M1" value={1} />
          <Metric when={a10} label="M2" value={2} />
          <Metric when={a10} label="M3" value={3} />
        </Surface>
      </UI>
      """

      # Chat mode (home_widget: false) allows > 2 metrics
      assert {:ok, _cir} = Compiler.compile(src_10, home_widget: false)

      # Home widget mode enforces small tile budget in linear time
      assert {:error, "layout", reason, hint} = Compiler.compile(src_10, home_widget: true)
      assert reason =~ "Small"
      assert hint =~ "<Match"

      # 30-level ref chain exceeds PR 1 VM depth budget (24) and is rejected cleanly
      decls_30 =
        ["const a0 = $size == \"regular\";"] ++
          Enum.map(1..30, fn i -> "const a#{i} = a#{i - 1} && a#{i - 1};" end)

      src_30 = """
      <UI summary="DAG too deep">
        #{Enum.join(decls_30, "\n  ")}
        <Surface><Metric when={a30} label="M1" value={1} /></Surface>
      </UI>
      """

      assert {:error, "exprs", depth_reason, _} = Compiler.compile(src_30, home_widget: false)
      assert depth_reason =~ "depth"
    end
  end

  describe "P0-5: validate_cir/1 trust boundary and security hardening" do
    test "rejects cyclic/forward expr refs, cyclic nodes, disallowed props, bad URLs, SVG url(), and forbidden keys" do
      {:ok, valid} =
        Compiler.compile("""
        <UI summary="Base valid">
          const data = useData({ ok: true });
          <Surface><Text>Hello</Text></Surface>
        </UI>
        """)

      assert :ok == Compiler.validate_cir(valid)

      # DynamicUIView.validate/3 refuses CIR v1 so it is never mis-wrapped as v5
      assert {:error, "view", _, _} = DynamicUIView.validate(valid, %{})

      # Forward / cyclic expr ref
      assert {:error, "exprs", _, _} =
               Compiler.validate_cir(Map.put(valid, "exprs", [["ref", 0]]))

      assert {:error, "exprs", _, _} =
               Compiler.validate_cir(Map.put(valid, "exprs", [["ref", 1], 42]))

      # Cyclic node graph
      cyclic_nodes = [
        %{"type" => "Stack", "children" => [1]},
        %{"type" => "Stack", "children" => [0]}
      ]

      assert {:error, "nodes", _, _} =
               Compiler.validate_cir(Map.put(valid, "nodes", cyclic_nodes))

      # Disallowed prop
      bad_prop_nodes = [
        %{"type" => "Text", "props" => %{"text" => "hi", "dangerouslySetInnerHTML" => "<b>x</b>"}}
      ]

      assert {:error, "props", _, _} =
               Compiler.validate_cir(
                 valid
                 |> Map.put("root", 0)
                 |> Map.put("nodes", bad_prop_nodes)
               )

      # Unsafe LinkCard URLs (javascript:, userinfo, whitespace)
      for bad_url <- [
            "javascript:alert(1)",
            "https://user:pass@example.com",
            "https://example.com/a b",
            "http://example.com"
          ] do
        nodes = [%{"type" => "LinkCard", "props" => %{"title" => "X", "href" => bad_url}}]

        assert {:error, "props", _, _} =
                 Compiler.validate_cir(valid |> Map.put("root", 0) |> Map.put("nodes", nodes))
      end

      # SVG paint url(...) injection
      bad_svg = [
        %{
          "type" => "Svg",
          "props" => %{
            "viewBox" => "0 0 24 24",
            "shapes" => [
              %{
                "type" => "Rect",
                "x" => 0,
                "y" => 0,
                "width" => 10,
                "height" => 10,
                "fill" => "url(#evil)"
              }
            ]
          }
        }
      ]

      assert {:error, "svg", _, _} =
               Compiler.validate_cir(valid |> Map.put("root", 0) |> Map.put("nodes", bad_svg))

      # Forbidden prototype keys in data / get(...)
      assert {:error, "data", _, _} =
               Compiler.validate_cir(Map.put(valid, "data", %{"nested" => %{"__proto__" => %{}}}))

      assert {:error, "exprs", _, _} =
               Compiler.validate_cir(Map.put(valid, "exprs", [["get", ["data"], "constructor"]]))
    end
  end

  describe "P0-6: UTF-8 multi-byte streaming truncation fuzz (Chinese + Emoji)" do
    test "compile_stream/2 produces Jason-encodable valid CIR v1 for EVERY byte prefix 0..N" do
      src = """
      <UI title="中文状态面板 🚀" summary="服务器负载与告警">
        const data = useData({ host: "上海节点-01 🌏", status: "正常 ✅", cpu: 37 });
        const [count, setCount] = useState(0);
        <Surface tone="neutral">
          <Stack gap="sm">
            <Text role="title">节点：{data.host} — {data.status}</Text>
            <Metric label="使用率" value={data.cpu} unit="%" />
            <Button label="点我 +1 🎯" onPress={() => setCount(count + 1)} />
          </Stack>
        </Surface>
      </UI>
      """

      total = byte_size(src)

      for n <- 0..total do
        prefix = binary_part(src, 0, n)
        assert {:ok, cir} = Compiler.compile_stream(prefix)
        assert cir["version"] == 6
        assert cir["format"] == "cir/1"
        assert {:ok, json} = Jason.encode(cir)
        assert is_binary(json)
      end

      # Strict compile rejects invalid UTF-8
      assert {:error, "code", reason, _} = Compiler.compile(<<0xFF, 0xFE>>)
      assert reason =~ "UTF-8"
    end
  end

  describe "P1-1: Shared Scanner handles fences, inline code, string escapes, and chunk boundaries" do
    test "ignores <UI> inside ``` / ~~~ fences and inline backticks, handles </UI> inside strings and </UI >" do
      md = """
      Inline `<UI><Surface><Text>fake</Text></Surface></UI>` and:
      ```jsx
      <UI><Surface><Text>fenced1</Text></Surface></UI>
      ```
      ~~~tsx
      <UI><Surface><Text>fenced2</Text></Surface></UI>
      ~~~
      Real:
      <UI title="Real">
        <Surface><Text>{"Literal </UI> inside string"}</Text></Surface>
      </UI >
      After text.
      """

      assert {:ok, before_t, ui_src, after_t} = Scanner.extract_first(md)
      assert before_t =~ "Real:"
      assert ui_src =~ "Literal </UI> inside string"
      assert String.trim(after_t) == "After text."

      # Incremental 1-byte streaming produces the exact same boundaries (zero fence double-flip!)
      st =
        Enum.reduce(1..byte_size(md), Scanner.new(), fn n, acc ->
          Scanner.advance(acc, binary_part(md, 0, n), n == byte_size(md))
        end)

      assert {:ok, ^before_t, ^ui_src, ^after_t, true} = Scanner.slice_state(st, md)
    end
  end

  describe "R3 regressions (P0-2 truncation, P0-3 semantics, P0-5 validate_cir, P1 idioms & DoS)" do
    test "P0-2: compile_stream never raises on every single byte prefix 0..N including List/Match" do
      src = """
      <UI title="中文面板" summary="s">
        const data = useData({ items: [{ name: "网关" }] });
        <Surface>
          <Match regular={<Text>紧凑</Text>} expanded={<List each={data.items}>{(i) => (<Item title={i.name} />)}</List>} />
        </Surface>
      </UI>
      """

      for len <- 0..byte_size(src) do
        prefix = binary_part(src, 0, len)
        assert {:ok, cir} = Compiler.compile_stream(prefix)
        assert cir["version"] == 6
        assert cir["format"] == "cir/1"
      end
    end

    test "P0-3: inline spaces, data.price-1, plus/orVal/andVal ops, and structural idioms" do
      wrap = fn body ->
        """
        <UI summary="s">
          const data = useData({ first: "Ada", last: "Lovelace", items: [{ name: "a" }], price: 3, nick: "" });
          const [n, setN] = useState(1);
          const [q, setQ] = useState("ab");
          #{body}
        </UI>
        """
      end

      assert {:ok, c1} = Compiler.compile(wrap.("<Text>Hello {data.first}!</Text>"))
      text1 = Enum.find(c1["nodes"], &(&1["type"] == "Text"))
      expr1 = Enum.at(c1["exprs"], text1["props"]["text"]["$expr"])
      assert expr1 == ["concat", "Hello ", ["data", "first"], "!"]

      assert {:ok, c2} = Compiler.compile(wrap.("<Text>{data.first} {data.last}</Text>"))
      text2 = Enum.find(c2["nodes"], &(&1["type"] == "Text"))
      expr2 = Enum.at(c2["exprs"], text2["props"]["text"]["$expr"])
      assert expr2 == ["concat", ["data", "first"], " ", ["data", "last"]]

      assert {:ok, c3} = Compiler.compile(wrap.("<Text>{data.price-1}</Text>"))
      text3 = Enum.find(c3["nodes"], &(&1["type"] == "Text"))

      assert Enum.at(c3["exprs"], text3["props"]["text"]["$expr"]) == [
               "sub",
               ["data", "price"],
               1
             ]

      assert {:ok, c4} = Compiler.compile(wrap.(~s(<Text>{"$" + data.price}</Text>)))
      text4 = Enum.find(c4["nodes"], &(&1["type"] == "Text"))

      assert Enum.at(c4["exprs"], text4["props"]["text"]["$expr"]) == [
               "plus",
               "$",
               ["data", "price"]
             ]

      assert {:ok, c5} = Compiler.compile(wrap.(~s(<Text>{data.nick || "anon"}</Text>)))
      text5 = Enum.find(c5["nodes"], &(&1["type"] == "Text"))

      assert Enum.at(c5["exprs"], text5["props"]["text"]["$expr"]) == [
               "orVal",
               ["data", "nick"],
               "anon"
             ]

      assert {:ok, c6} = Compiler.compile(wrap.(~s(<Text>{data.first && "yes"}</Text>)))
      text6 = Enum.find(c6["nodes"], &(&1["type"] == "Text"))

      assert Enum.at(c6["exprs"], text6["props"]["text"]["$expr"]) == [
               "andVal",
               ["data", "first"],
               "yes"
             ]

      for body <- [
            "<List>{data.items.map(i => <Item title={i.name} />)}</List>",
            "<List>{data.items.map((i, k) => (<Item title={i.name} />))}</List>",
            "<Stack>{n > 0 && <Text>x</Text>}</Stack>",
            "<Stack>{n > 0 && (<Text>x</Text>)}</Stack>",
            "<List each={data.items}>{i => <Item title={i.name} />}</List>",
            "<Input bind={q} />",
            "<Surface>Bare container text</Surface>"
          ] do
        assert {:ok, cir} = Compiler.compile(wrap.(body))
        assert :ok == Compiler.validate_cir(cir)
      end
    end

    test "P0-5: validate_cir rejects dynamic Media/LinkCard URLs, regex newline bypass, /api/ media, OOB handler refs, nested each, and forbidden keys" do
      {:ok, base} =
        Compiler.compile("""
        <UI summary="s">
          const [q, setQ] = useState("a");
          <Surface><Text>{q}</Text></Surface>
        </UI>
        """)

      bad_media =
        base
        |> Map.put("root", 0)
        |> Map.put("nodes", [%{"type" => "Media", "props" => %{"src" => %{"$expr" => 0}}}])

      assert {:error, "props", _, _} = Compiler.validate_cir(bad_media)

      bad_api =
        base
        |> Map.put("root", 0)
        |> Map.put("nodes", [%{"type" => "Media", "props" => %{"src" => "/api/v1/secret"}}])

      assert {:error, "props", _, _} = Compiler.validate_cir(bad_api)

      bad_state_key = Map.put(base, "state", %{"q\n" => %{"type" => "string", "init" => "a"}})
      assert {:error, "state", _, _} = Compiler.validate_cir(bad_state_key)

      bad_handler = Map.put(base, "handlers", [[["set", "q", 99]]])
      assert {:error, "handlers", _, _} = Compiler.validate_cir(bad_handler)

      bad_handler_neg = Map.put(base, "handlers", [[["set", "q", -1]]])
      assert {:error, "handlers", _, _} = Compiler.validate_cir(bad_handler_neg)

      bad_consts = Map.put(base, "consts", [%{"__proto__" => 1}])
      assert {:error, "consts", _, _} = Compiler.validate_cir(bad_consts)

      bad_bind =
        base
        |> Map.put("root", 0)
        |> Map.put("nodes", [%{"type" => "Input", "props" => %{"bind" => "missing"}}])

      assert {:error, "props", _, _} = Compiler.validate_cir(bad_bind)
    end

    test "P1 DoS: exponential summary concat and 64KB expression chains finish safely within budgets" do
      src =
        "<UI>const data = useData({x:\"a\"});const a0=`${data.x}`;" <>
          Enum.map_join(1..5, "", fn i ->
            "const a#{i}=`" <> String.duplicate("${a#{i - 1}}", 60) <> "`;"
          end) <> "<Text>{a5}</Text></UI>"

      assert {:ok, cir} = Compiler.compile(src)
      assert String.length(cir["summary"]) <= 4000

      assert {:error, "exprs", _, _} =
               Compiler.compile("<UI><Text>{1" <> String.duplicate("+1", 3000) <> "}</Text></UI>")

      assert {:error, "exprs", _, _} =
               Compiler.compile(
                 "<UI>const data=useData({});<Text>{data" <>
                   String.duplicate(".trim()", 500) <> "}</Text></UI>"
               )
    end

    test "R4 P0: plus summary and $size evaluation never raise on maps, lists, charlists, or float overflow" do
      data_decl =
        ~S|const data = useData({"owner":{"name":"Ada"},"items":[{"t":1}],"scores":[72,105],"z":[0,1],"big":1e308});|

      for {body, expected_forbidden} <- [
            {~S|{'Owner: ' + data.owner}|, nil},
            {~S|{'Items: ' + data.items}|, nil},
            {~S|{'Scores: ' + data.scores}|, "Hi"},
            {~S|{'z: ' + data.z}|, <<0>>},
            {~S|{data.big + data.big}|, nil}
          ] do
        src = "<UI>" <> data_decl <> "<Surface><Text>" <> body <> "</Text></Surface></UI>"
        assert {:ok, cir} = Compiler.compile(src)
        assert is_binary(cir["summary"])

        if expected_forbidden do
          refute String.contains?(cir["summary"], expected_forbidden)
        end
      end

      overflow_when =
        "<UI summary=\"s\"><Surface><Text when={$size === (1e308 + 1e308)}>y</Text></Surface></UI>"

      assert {:ok, cir_overflow} = Compiler.compile(overflow_when, home_widget: true)
      assert :ok = Compiler.validate_cir(cir_overflow, home_widget: true)
    end

    test "R4 P1: streaming <Svg> half-tags preserve existing nodes and state slots without placeholder rollback" do
      base = """
      <UI title="Net">
        const [count, setCount] = useState(1);
        const [open, setOpen] = useState(false);
        const [q, setQ] = useState("");
        <Surface>
          <Text>{count}</Text>
          <Svg viewBox="0 0 100 40">
            <Rect x="0" y="0" width="100" height="40" fill="#111" />
      """

      for partial <- [base <> "<P", base <> "<C", base <> "<Path d=\"M0 0\""] do
        assert {:ok, cir} = Compiler.compile_stream_checked(partial)
        assert map_size(cir["state"]) == 3
        assert length(cir["nodes"]) >= 3
      end
    end

    test "R4 P1 & P2: closed streaming frame enforces full validate_cir, plus clock/multi-key $expr/LinkCard https checks" do
      # Closed streaming frame with undeclared bind fails strict validation
      assert {:error, "props", _, _} =
               Compiler.compile_stream_checked("<UI><Surface><Input bind=\"q\" /></Surface></UI>")

      # Closed streaming frame with 3 metrics in home_widget mode fails regular tile budget
      three_metrics =
        "<UI><Surface><Metric label=\"a\" value={1}/><Metric label=\"b\" value={2}/><Metric label=\"c\" value={3}/></Surface></UI>"

      assert {:error, "layout", _, _} =
               Compiler.compile_stream_checked(three_metrics, home_widget: true)

      # Public compile_stream/2 never emits an invalid streaming:false frame
      assert {:ok, fallback} =
               Compiler.compile_stream("<UI><Surface><Input bind=\"q\" /></Surface></UI>")

      assert fallback["streaming"] == true
      assert :ok = Compiler.validate_cir(fallback)

      {:ok, valid} = Compiler.compile("<UI><Surface><Text>ok</Text></Surface></UI>")

      # P2: reject clock: nil
      assert {:error, "clock", _, _} = Compiler.validate_cir(Map.put(valid, "clock", nil))

      # P2: reject multi-key $expr object
      bad_expr_obj =
        valid
        |> Map.put("root", 0)
        |> Map.put("exprs", ["hi"])
        |> Map.put("nodes", [
          %{"type" => "Text", "props" => %{"value" => %{"$expr" => 0, "a" => 1}}}
        ])

      assert {:error, "props", _, _} = Compiler.validate_cir(bad_expr_obj)

      # P2: LinkCard favicon/ogImage must be https:// (not /cas/...)
      bad_favicon =
        valid
        |> Map.put("root", 0)
        |> Map.put("nodes", [
          %{
            "type" => "LinkCard",
            "props" => %{"href" => "https://example.com", "favicon" => "/cas/abc"}
          }
        ])

      assert {:error, "props", _, _} = Compiler.validate_cir(bad_favicon)

      # P2: expand / refresh handler ops take 0 arguments
      bad_refresh = Map.put(valid, "handlers", [[["refresh", 123]]])
      assert {:error, "handlers", _, _} = Compiler.validate_cir(bad_refresh)

      bad_expand = Map.put(valid, "handlers", [[["expand", "extra"]]])
      assert {:error, "handlers", _, _} = Compiler.validate_cir(bad_expand)

      ok_refresh = Map.put(valid, "handlers", [[["refresh"]]])
      assert :ok = Compiler.validate_cir(ok_refresh)
    end

    test "three-size <Match> compiles all four branches and evaluates small hard budget vs medium/large soft advisories" do
      balanced = """
      <UI title="Sales" summary="Daily sales summary">
        <Surface>
          <Match
            small={<Metric label="Revenue" value="$12,580" />}
            medium={
              <Grid cols={3}>
                <Metric label="Revenue" value="$12,580" />
                <Metric label="Orders" value={342} />
                <Metric label="AOV" value="$36.8" />
              </Grid>
            }
            large={
              <Stack>
                <Grid cols={3}>
                  <Metric label="Revenue" value="$12,580" />
                  <Metric label="Orders" value={342} />
                  <Metric label="AOV" value="$36.8" />
                </Grid>
                <List>
                  <Item title="Order #101" />
                  <Item title="Order #102" />
                  <Item title="Order #103" />
                </List>
              </Stack>
            }
            default={<Text>Full workspace view</Text>}
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = Compiler.compile(balanced, home_widget: true)
      assert :ok == Compiler.validate_cir(cir, home_widget: true)
      match_node = Enum.find(cir["nodes"], &(&1["type"] == "Match"))
      assert is_integer(match_node["cases"]["small"])
      assert is_integer(match_node["cases"]["medium"])
      assert is_integer(match_node["cases"]["large"])
      assert is_integer(match_node["cases"]["default"])
      assert [] == Compiler.tile_budget_advisories(cir, home_widget: true)

      # Medium & large overflow remain valid (soft advisory only) when small stays within budget
      over_medium_and_large = """
      <UI title="Dense Home" summary="Dense medium and large branches">
        <Surface>
          <Match
            small={<Metric label="Primary" value={1} />}
            medium={
              <Stack>
                <Metric label="M1" value={1} />
                <Metric label="M2" value={2} />
                <Metric label="M3" value={3} />
                <Metric label="M4" value={4} />
                <Metric label="M5" value={5} />
              </Stack>
            }
            large={
              <Stack>
                <Metric label="L1" value={1} />
                <Metric label="L2" value={2} />
                <Metric label="L3" value={3} />
                <Metric label="L4" value={4} />
                <Metric label="L5" value={5} />
                <Metric label="L6" value={6} />
                <Metric label="L7" value={7} />
                <Button label="B1" onPress={() => expand()} />
                <Button label="B2" onPress={() => expand()} />
                <Button label="B3" onPress={() => expand()} />
                <Button label="B4" onPress={() => expand()} />
                <Button label="B5" onPress={() => expand()} />
              </Stack>
            }
            default={<Text>Expanded</Text>}
          />
        </Surface>
      </UI>
      """

      assert {:ok, dense_cir} = Compiler.compile(over_medium_and_large, home_widget: true)
      assert :ok == Compiler.validate_cir(dense_cir, home_widget: true)

      advisories = Compiler.tile_budget_advisories(dense_cir, home_widget: true)
      assert Enum.any?(advisories, &(&1 =~ "Medium tile advisory" and &1 =~ "Metric"))
      assert Enum.any?(advisories, &(&1 =~ "Large tile advisory" and &1 =~ "Metric"))
      assert Enum.any?(advisories, &(&1 =~ "Large tile advisory" and &1 =~ "buttons"))
      assert [] == Compiler.tile_budget_advisories(dense_cir, home_widget: false)

      # Small list items & actions overflow are strictly rejected in home_widget mode
      small_list_overflow = """
      <UI summary="Too many small items">
        <Surface>
          <List>
            <Item title="1" /><Item title="2" /><Item title="3" />
            <Item title="4" /><Item title="5" />
          </List>
        </Surface>
      </UI>
      """

      assert {:error, "layout", list_reason, list_hint} =
               Compiler.compile(small_list_overflow, home_widget: true)

      assert list_reason =~ "Small"
      assert list_hint =~ "<Match"

      small_action_overflow = """
      <UI summary="Too many small actions">
        <Surface>
          <Button label="A" onPress={() => expand()} />
          <Button label="B" onPress={() => expand()} />
        </Surface>
      </UI>
      """

      assert {:error, "layout", action_reason, _} =
               Compiler.compile(small_action_overflow, home_widget: true)

      assert action_reason =~ "Small"
    end

    test "Match fallback matrix, legacyMediumAsSmall, $size deref/includes/const, Tabs max, and shared-node counting" do
      five_metrics =
        "<Stack>" <>
          Enum.map_join(1..5, "", &"<Metric label=\"M#{&1}\" value={#{&1}} />") <>
          "</Stack>"

      seven_metrics =
        "<Stack>" <>
          Enum.map_join(1..7, "", &"<Metric label=\"L#{&1}\" value={#{&1}} />") <>
          "</Stack>"

      # 1. Match missing-branch matrix aligned 1:1 with viewTree.ts MATCH_CASE_FALLBACK:
      #    medium fallback order: ["medium", "regular", "small", "default", "large"]

      # {small, large, default}: medium falls back to small (1 metric -> no Medium advisory); large has 7 -> Large advisory
      m_sld = """
      <UI summary="Match s/l/d">
        <Surface>
          <Match
            small={<Metric label="S" value={1} />}
            large={#{seven_metrics}}
            default={#{five_metrics}}
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir_sld} = Compiler.compile(m_sld, home_widget: true)
      adv_sld = Compiler.tile_budget_advisories(cir_sld, home_widget: true)
      refute Enum.any?(adv_sld, &(&1 =~ "Medium"))
      assert Enum.any?(adv_sld, &(&1 =~ "Large"))

      # {regular, large}: medium falls back to regular (1 metric -> no Medium advisory); large has 7 -> Large advisory
      m_rl = """
      <UI summary="Match r/l">
        <Surface>
          <Match
            regular={<Metric label="R" value={1} />}
            large={#{seven_metrics}}
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir_rl} = Compiler.compile(m_rl, home_widget: true)
      adv_rl = Compiler.tile_budget_advisories(cir_rl, home_widget: true)
      refute Enum.any?(adv_rl, &(&1 =~ "Medium"))
      assert Enum.any?(adv_rl, &(&1 =~ "Large"))

      # {small, default}: medium falls back to small (no Medium advisory); large falls back to default (7 metrics -> Large advisory)
      m_sd = """
      <UI summary="Match s/d">
        <Surface>
          <Match
            small={<Metric label="S" value={1} />}
            default={#{seven_metrics}}
          />
        </Surface>
      </UI>
      """

      assert {:ok, cir_sd} = Compiler.compile(m_sd, home_widget: true)
      adv_sd = Compiler.tile_budget_advisories(cir_sd, home_widget: true)
      refute Enum.any?(adv_sd, &(&1 =~ "Medium"))
      assert Enum.any?(adv_sd, &(&1 =~ "Large"))

      # {large} only: small gets nil (0 metrics -> ok), medium falls back to large (7 metrics -> Medium & Large advisories)
      m_l = """
      <UI summary="Match l only">
        <Surface>
          <Match large={#{seven_metrics}} />
        </Surface>
      </UI>
      """

      assert {:ok, cir_l} = Compiler.compile(m_l, home_widget: true)
      adv_l = Compiler.tile_budget_advisories(cir_l, home_widget: true)
      assert Enum.any?(adv_l, &(&1 =~ "Medium"))
      assert Enum.any?(adv_l, &(&1 =~ "Large"))

      # 2. Legacy two-size card ($size != "small" without explicit medium):
      #    medium follows legacyMediumAsSmall -> hidden in medium -> NO false-positive Medium advisory
      legacy_two_size = """
      <UI summary="Legacy two-size card">
        <Surface>
          <Metric label="Headline" value={1} />
          <Stack when={$size != "small"}>
            #{five_metrics}
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, cir_legacy} = Compiler.compile(legacy_two_size, home_widget: true)
      adv_legacy = Compiler.tile_budget_advisories(cir_legacy, home_widget: true)
      refute Enum.any?(adv_legacy, &(&1 =~ "Medium"))

      # 3. $size ref deref (const sz = $size): sz != "regular" passes small; sz == "regular" blocked
      sz_neq_regular = """
      <UI summary="sz != regular">
        const sz = $size;
        <Surface>
          <Stack when={sz != "regular"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, _cir} = Compiler.compile(sz_neq_regular, home_widget: true)

      sz_eq_regular = """
      <UI summary="sz == regular">
        const sz = $size;
        <Surface>
          <Stack when={sz == "regular"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:error, "layout", eq_reason, _} = Compiler.compile(sz_eq_regular, home_widget: true)
      assert eq_reason =~ "Small"

      # 4. "large|expanded".includes($size) allowed in small
      includes_src = """
      <UI summary="includes size">
        <Surface>
          <Stack when={"large|expanded".includes($size)}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, _cir} = Compiler.compile(includes_src, home_widget: true)

      # 5. Unknown-left && known-false-right (data.show && $size == "expanded") allowed in small
      andval_false_right = """
      <UI summary="andVal false right">
        const data = useData({ show: true });
        <Surface>
          <Stack when={data.show && $size == "expanded"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, _cir} = Compiler.compile(andval_false_right, home_widget: true)

      # 6. ["const", 0] dereference in validate_cir against ["env", "size"]
      {:ok, base_cir} =
        Compiler.compile("<UI summary=\"const deref\"><Surface><Text>ok</Text></Surface></UI>")

      const_hidden_cir =
        base_cir
        |> Map.put("consts", ["regular"])
        |> Map.put("exprs", [["neq", ["env", "size"], ["const", 0]]])
        |> Map.put("nodes", [
          %{"type" => "Stack", "when" => 0, "children" => [1, 2, 3]},
          %{"type" => "Metric", "props" => %{"value" => "1"}},
          %{"type" => "Metric", "props" => %{"value" => "2"}},
          %{"type" => "Metric", "props" => %{"value" => "3"}}
        ])
        |> Map.put("root", 0)

      assert :ok = Compiler.validate_cir(const_hidden_cir, home_widget: true)

      const_shown_cir =
        Map.put(const_hidden_cir, "exprs", [["eq", ["env", "size"], ["const", 0]]])

      assert {:error, "layout", _, _} = Compiler.validate_cir(const_shown_cir, home_widget: true)

      # 7. ["not", ["and", unknown, true]] stays unknown (conservatively visible -> caught in small)
      not_and_unknown_cir =
        const_hidden_cir
        |> Map.put("exprs", [["data", "flag"], ["and", ["ref", 0], true], ["not", ["ref", 1]]])
        |> put_in(["nodes", Access.at(0), "when"], 2)

      assert {:error, "layout", _, _} =
               Compiler.validate_cir(not_and_unknown_cir, home_widget: true)

      # 8. Shared node index (children: [1, 1, 1]) is counted 3 times and caught by Small hard budget
      shared_node_cir =
        base_cir
        |> Map.put("nodes", [
          %{"type" => "Stack", "children" => [1, 1, 1]},
          %{"type" => "Metric", "props" => %{"value" => "1"}}
        ])
        |> Map.put("root", 0)

      assert {:error, "layout", shared_reason, _} =
               Compiler.validate_cir(shared_node_cir, home_widget: true)

      assert shared_reason =~ "Small"

      # 9. <Tabs> with 3 tabs (1 Metric + 2 Items per tab) takes per-field max, not sum
      tabs_src = """
      <UI summary="3 tabs">
        <Surface>
          <Tabs active="t1">
            <Tab id="t1" label="A">
              <Metric label="M1" value={1} />
              <List><Item title="A1" /><Item title="A2" /></List>
            </Tab>
            <Tab id="t2" label="B">
              <Metric label="M2" value={2} />
              <List><Item title="B1" /><Item title="B2" /></List>
            </Tab>
            <Tab id="t3" label="C">
              <Metric label="M3" value={3} />
              <List><Item title="C1" /><Item title="C2" /></List>
            </Tab>
          </Tabs>
        </Surface>
      </UI>
      """

      assert {:ok, tabs_cir} = Compiler.compile(tabs_src, home_widget: true)
      assert :ok = Compiler.validate_cir(tabs_cir, home_widget: true)
      assert [] == Compiler.tile_budget_advisories(tabs_cir, home_widget: true)

      # 10. orVal with unknown left + truthy fallback returns :truthy (NOT concrete right value),
      # so value comparisons stay unknown and Small hard budget still catches 3+ Metrics.
      orval_neq_src = """
      <UI summary="orVal neq fallback">
        const data = useData({ mode: "full" });
        const mode = data.mode || "compact";
        <Surface>
          <Stack when={mode != "compact"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:error, "layout", orval_neq_reason, _} =
               Compiler.compile(orval_neq_src, home_widget: true)

      assert orval_neq_reason =~ "Small"

      orval_eq_src = """
      <UI summary="orVal eq other">
        const data = useData({ mode: "full" });
        const mode = data.mode || "compact";
        <Surface>
          <Stack when={mode == "full"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:error, "layout", orval_eq_reason, _} =
               Compiler.compile(orval_eq_src, home_widget: true)

      assert orval_eq_reason =~ "Small"

      orval_state_src = """
      <UI summary="orVal state fallback">
        const [tab, setTab] = useState("all");
        const cur = tab || "today";
        <Surface>
          <Stack when={cur == "all"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:error, "layout", orval_state_reason, _} =
               Compiler.compile(orval_state_src, home_widget: true)

      assert orval_state_reason =~ "Small"

      # 11. concat containing :truthy / :falsy operands never crashes and stays :unknown
      concat_truthy_falsy_cir =
        base_cir
        |> Map.put("exprs", [
          ["orVal", ["data", "mode"], "compact"],
          ["andVal", ["data", "show"], false],
          ["concat", "prefix-", ["ref", 0], "-", ["ref", 1]],
          ["eq", ["ref", 2], "prefix-compact-false"]
        ])
        |> Map.put("nodes", [
          %{"type" => "Stack", "when" => 3, "children" => [1, 2, 3]},
          %{"type" => "Metric", "props" => %{"value" => "1"}},
          %{"type" => "Metric", "props" => %{"value" => "2"}},
          %{"type" => "Metric", "props" => %{"value" => "3"}}
        ])
        |> Map.put("root", 0)

      assert {:error, "layout", _, _} =
               Compiler.validate_cir(concat_truthy_falsy_cir, home_widget: true)

      # 12. Unused orphan `const isMed = $size == "medium"` does NOT trigger explicit_medium?
      # (legacy two-size card still falls back to small in medium without false Medium advisories)
      unused_medium_src = """
      <UI summary="Unused medium decl">
        const isMed = $size == "medium";
        <Surface>
          <Stack when={$size != "small"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
            <Metric label="M4" value={4} />
            <Metric label="M5" value={5} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, unused_med_cir} = Compiler.compile(unused_medium_src, home_widget: true)
      unused_med_advisories = Compiler.tile_budget_advisories(unused_med_cir, home_widget: true)
      refute Enum.any?(unused_med_advisories, &(&1 =~ "Medium"))
      assert [] == unused_med_advisories

      # 13. Reachable $size == "medium" inside .map() templateNode triggers explicit_medium?
      map_template_medium_src = """
      <UI summary="Map template explicit medium">
        const data = useData({ rows: ["a", "b"] });
        <Surface>
          <List>
            {data.rows.map(r => <Item title={r} when={$size == "medium"} />)}
          </List>
          <Stack when={$size != "small"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
            <Metric label="M4" value={4} />
            <Metric label="M5" value={5} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, map_med_cir} = Compiler.compile(map_template_medium_src, home_widget: true)
      map_med_advisories = Compiler.tile_budget_advisories(map_med_cir, home_widget: true)
      assert Enum.any?(map_med_advisories, &(&1 =~ "Medium"))
    end

    test "three-size topological budget stress and boundary cases (large tree, deep expr DAG, empty, all-hidden, dynamic)" do
      # Boundary: empty / malformed CIR inputs never crash
      assert [] == Compiler.tile_budget_advisories(%{})
      assert [] == Compiler.tile_budget_advisories(%{"nodes" => [], "exprs" => [], "root" => 0})
      assert [] == Compiler.tile_budget_advisories(nil)

      # Boundary: all nodes hidden across all tile sizes -> zero advisories and passes small budget
      all_hidden = """
      <UI summary="Expanded only">
        <Surface>
          <Stack when={$size == "expanded"}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
            <Metric label="M4" value={4} />
            <Metric label="M5" value={5} />
            <Metric label="M6" value={6} />
            <Metric label="M7" value={7} />
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, hidden_cir} = Compiler.compile(all_hidden, home_widget: true)
      assert [] == Compiler.tile_budget_advisories(hidden_cir, home_widget: true)

      # Boundary: dynamic unknown condition is conservatively counted
      dynamic_when = """
      <UI summary="Dynamic visibility">
        const data = useData({ show: true });
        <Surface>
          <Match
            small={<Metric label="S1" value={1} />}
            medium={
              <Stack when={data.show}>
                <Metric label="M1" value={1} />
                <Metric label="M2" value={2} />
                <Metric label="M3" value={3} />
                <Metric label="M4" value={4} />
                <Metric label="M5" value={5} />
              </Stack>
            }
            large={<Metric label="L1" value={1} />}
            default={<Text>Default</Text>}
          />
        </Surface>
      </UI>
      """

      assert {:ok, dyn_cir} = Compiler.compile(dynamic_when, home_widget: true)
      dyn_advisories = Compiler.tile_budget_advisories(dyn_cir, home_widget: true)
      assert Enum.any?(dyn_advisories, &(&1 =~ "Medium tile advisory"))

      # Stress: deep 10-level shared expression DAG (2^10 paths) + wide nested layout tree (~200 nodes)
      decls =
        ["const s0 = $size == \"medium\";", "const l0 = $size == \"large\";"] ++
          Enum.map(1..10, fn i ->
            "const s#{i} = s#{i - 1} && s#{i - 1};\n  const l#{i} = l#{i - 1} && l#{i - 1};"
          end)

      medium_items =
        Enum.map_join(1..8, "\n", fn i -> "<Item title=\"M#{i}\" />" end)

      large_items =
        Enum.map_join(1..14, "\n", fn i -> "<Item title=\"L#{i}\" />" end)

      padding_texts =
        Enum.map_join(1..150, "\n", fn i -> "<Text>N#{i}</Text>" end)

      stress_src = """
      <UI summary="Deep DAG and wide tree stress">
        #{Enum.join(decls, "\n  ")}
        <Surface>
          <Stack when={$size == "small"}>
            <Metric label="Core" value={42} />
          </Stack>
          <Stack when={s10}>
            <List>#{medium_items}</List>
          </Stack>
          <Stack when={l10}>
            <List>#{large_items}</List>
            <Stack>#{padding_texts}</Stack>
          </Stack>
        </Surface>
      </UI>
      """

      assert {:ok, stress_cir} = Compiler.compile(stress_src, home_widget: true)
      assert :ok == Compiler.validate_cir(stress_cir, home_widget: true)
      stress_advisories = Compiler.tile_budget_advisories(stress_cir, home_widget: true)
      assert Enum.any?(stress_advisories, &(&1 =~ "Medium tile advisory" and &1 =~ "list items"))
      assert Enum.any?(stress_advisories, &(&1 =~ "Large tile advisory" and &1 =~ "list items"))

      # Stress: synthetic diamond DAG in node table (20 levels -> 2^20 rendered paths)
      # finishes in O(N) linear time via bottom-up memoization and reports capped Metric advisories.
      diamond_nodes =
        Enum.map(0..19, fn i ->
          %{"type" => "Stack", "children" => [i + 1, i + 1]}
        end) ++ [%{"type" => "Metric", "props" => %{"value" => 1}}]

      diamond_cir = %{"nodes" => diamond_nodes, "exprs" => [], "root" => 0}
      diamond_advisories = Compiler.tile_budget_advisories(diamond_cir, home_widget: true)
      assert Enum.any?(diamond_advisories, &(&1 =~ "Medium" and &1 =~ "Metric"))
      assert Enum.any?(diamond_advisories, &(&1 =~ "Large" and &1 =~ "Metric"))
    end
  end
end
