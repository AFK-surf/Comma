defmodule SalixStore.IntelligentUI.MediaCASTest do
  use SystemsClock.Case, async: false

  alias SalixStore.IntelligentUI.{Compiler, MediaCAS}
  alias SalixStore.S3

  # Valid minimal magic-byte headers meeting strict length & structure checks
  @png_bytes <<0x89, "PNG\r\n", 0x1A, "\n", 13::big-32, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0,
               0, 0>>
  @jpeg_bytes <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1>>
  @webp_bytes <<"RIFF", 20::little-32, "WEBP", "VP8 ", 8::little-32, 0, 0, 0, 0, 0, 0, 0, 0>>
  @gif_bytes <<"GIF89a", 1::little-16, 1::little-16, 0, 0, 0, 0, 0, 0>>
  @avif_bytes <<20::big-32, "ftyp", "avif", 0, 0, 0, 0, "mif1">>
  @svg_bytes ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>|

  defmodule PublicResolver do
    def getaddrs(~c"avatars.githubusercontent.com", :inet), do: {:ok, [{185, 199, 108, 133}]}
    def getaddrs(~c"avatars.slack-edge.com", :inet), do: {:ok, [{54, 192, 18, 42}]}
    def getaddrs(~c"evil-internal.example", :inet), do: {:ok, [{169, 254, 169, 254}]}
    def getaddrs(~c"evil-v6.example", :inet), do: {:ok, [{0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001}]}
    def getaddrs(_host, _family), do: {:error, :nxdomain}
  end

  setup do
    prev_secret = SystemsRuntime.get_env(:salix_store, :intelligent_ui_media_secret)
    SystemsRuntime.put_env(:salix_store, :intelligent_ui_media_secret, "test-media-cas-secret-v1")

    on_exit(fn ->
      case prev_secret do
        nil -> SystemsRuntime.delete_env(:salix_store, :intelligent_ui_media_secret)
        val -> SystemsRuntime.put_env(:salix_store, :intelligent_ui_media_secret, val)
      end
    end)

    :ok
  end

  describe "unified 3A/3B signed CAS contract, DNS pinning, and fetch round-trip" do
    test "ingests PNG/JPEG/WebP/GIF/AVIF with DNS-pinned Req options and emits query-less /v1/comma/cas/ui/v1... + cas:<sha>.<ext>" do
      samples = [
        {"image/png", "png", @png_bytes},
        {"image/jpeg", "jpg", @jpeg_bytes},
        {"image/webp", "webp", @webp_bytes},
        {"image/gif", "gif", @gif_bytes},
        {"image/avif", "avif", @avif_bytes}
      ]

      web_path_re = ~r/\A\/v1\/comma\/cas\/ui\/[a-zA-Z0-9._\-\/]{1,512}\z/
      web_cas_re = ~r/\Acas:[a-zA-Z0-9._\-\/]{4,256}\z/
      parent = self()

      for {mime, expected_ext, bytes} <- samples do
        adapter = fn request ->
          send(
            parent,
            {:req_seen, URI.to_string(request.url), request.headers, request.options}
          )

          {request,
           %Req.Response{
             status: 200,
             headers: %{"content-type" => [mime]},
             body: bytes
           }}
        end

        assert {:ok, res} =
                 MediaCAS.ingest_url("https://avatars.githubusercontent.com/u/42",
                   resolver: PublicResolver,
                   ttl_seconds: 300,
                   http_options: [adapter: adapter]
                 )

        assert_received {:req_seen, pinned_url, headers, req_opts}
        assert pinned_url == "https://185.199.108.133/u/42"
        assert headers["host"] == ["avatars.githubusercontent.com"]
        assert headers["accept-encoding"] == ["identity"]

        assert Keyword.get(req_opts[:connect_options], :hostname) ==
                 "avatars.githubusercontent.com"

        assert req_opts[:compressed] == false
        assert req_opts[:redirect] == false

        assert res.ext == expected_ext
        assert res.content_type == mime
        assert res.size == byte_size(bytes)
        assert res.cas_ref == "cas:#{res.digest}.#{expected_ext}"
        assert Regex.match?(web_path_re, res.path)
        assert Regex.match?(web_cas_re, res.cas_ref)
        refute String.contains?(res.path, ["?", "=", "&", "..", "%", "\\"])

        "/v1/comma/cas/ui/" <> token = res.path

        assert {:ok, ^mime, ^bytes, remaining} = MediaCAS.fetch_signed_token(token)
        assert remaining > 0 and remaining <= 600

        assert {:ok, %{body: ^bytes}} =
                 S3.get("cas/intelligent_ui/#{res.digest}.#{expected_ext}")
      end
    end

    test "rejects expired and tampered tokens deterministically" do
      base_now = 1_800_000_000

      assert {:ok, res} =
               MediaCAS.put_bytes(@png_bytes, "image/png",
                 ttl_seconds: 60,
                 now: base_now,
                 bucket_seconds: 1
               )

      "/v1/comma/cas/ui/" <> token = res.path
      ["v1", digest, ext, exp_str, sig] = String.split(token, ".", parts: 5)

      assert {:error, :invalid_signature} =
               MediaCAS.fetch_signed_token("v1.#{digest}.#{ext}.#{exp_str}.#{sig}x",
                 now: base_now
               )

      bad_exp = Integer.to_string(String.to_integer(exp_str) + 10)

      assert {:error, :invalid_signature} =
               MediaCAS.fetch_signed_token("v1.#{digest}.#{ext}.#{bad_exp}.#{sig}",
                 now: base_now
               )

      assert {:ok, "image/png", @png_bytes, 1} =
               MediaCAS.fetch_signed_token(token, now: base_now + 59)

      assert {:error, :expired} =
               MediaCAS.fetch_signed_token(token, now: base_now + 60)
    end

    test "stabilize_cir_media persists cas:<sha>.<ext> and resign_cir_media refreshes tokens on read" do
      base_now = 1_800_000_000

      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/png")
        |> Plug.Conn.send_resp(200, @png_bytes)
      end

      assert {:ok, cir} =
               Compiler.compile("""
               <UI summary="Avatars">
                 const data = useData({
                   rows: [{ title: "PR 1", people: [{ name: "Lin", src: "https://avatars.githubusercontent.com/u/1" }] }]
                 });
                 <Surface title="PRs">
                   <List>
                     <Item title="PR 1" people={[{ name: "Lin", src: "https://avatars.githubusercontent.com/u/1" }]} />
                   </List>
                 </Surface>
               </UI>
               """)

      stabilized =
        MediaCAS.stabilize_cir_media(cir,
          ingest_external: true,
          resolver: PublicResolver,
          http_options: [plug: plug],
          now: base_now
        )

      item = Enum.find(stabilized["nodes"], &(&1["type"] == "Item"))
      [%{"src" => cas_ref}] = item["props"]["people"]
      assert String.starts_with?(cas_ref, "cas:")
      refute String.contains?(cas_ref, "sha256:")

      # Read 2 hours later: resign_cir_media mints fresh bucket-aligned tokens across nodes, icon, people, and owner
      later = base_now + 7_201
      resigned = MediaCAS.resign_cir_media(stabilized, now: later, ttl_seconds: 900)
      resigned_1s = MediaCAS.resign_cir_media(stabilized, now: later + 1, ttl_seconds: 900)

      # 5-minute bucket alignment keeps tokens identical across reads 1s apart for browser cache hits
      assert resigned == resigned_1s

      resigned_item = Enum.find(resigned["nodes"], &(&1["type"] == "Item"))
      [%{"src" => "/v1/comma/cas/ui/" <> fresh_token}] = resigned_item["props"]["people"]

      assert {:ok, "image/png", @png_bytes, remaining} =
               MediaCAS.fetch_signed_token(fresh_token, now: later)

      assert remaining >= 900 and remaining < 1_200

      # Also verify arbitrary keys (owner.src) and top-level cir["icon"] stabilize and re-sign (projection.exs)
      {:ok, initial_path, _} =
        MediaCAS.sign_path(res_digest = String.duplicate("a", 64), "png",
          now: base_now,
          ttl_seconds: 60
        )

      cas = "cas:#{res_digest}.png"
      {:ok, fresh_path, _} = MediaCAS.sign_path(res_digest, "png", now: later, ttl_seconds: 60)

      {:ok, proj_cir} =
        Compiler.compile("""
        <UI summary="Proj">
          const data = useData({
            rows: [{ title: "A", owner: { name: "Alex", src: "#{initial_path}" }, people: [{ name: "Lin", src: "#{initial_path}" }] }]
          });
          <Surface icon="#{initial_path}" title="Card">
            <List each={data.rows}>{(i) => <Item title={i.title} people={[i.owner]} />}</List>
          </Surface>
        </UI>
        """)

      stable_proj = MediaCAS.stabilize_cir_media(proj_cir)
      assert stable_proj["icon"] == cas
      assert Enum.at(stable_proj["nodes"], stable_proj["root"])["props"]["icon"] == cas
      assert hd(stable_proj["data"]["rows"])["owner"]["src"] == cas
      assert hd(hd(stable_proj["data"]["rows"])["people"])["src"] == cas

      resigned_proj = MediaCAS.resign_cir_media(stable_proj, now: later, ttl_seconds: 60)
      assert resigned_proj["icon"] == fresh_path
      assert Enum.at(resigned_proj["nodes"], resigned_proj["root"])["props"]["icon"] == fresh_path
      assert hd(resigned_proj["data"]["rows"])["owner"]["src"] == fresh_path
      assert hd(hd(resigned_proj["data"]["rows"])["people"])["src"] == fresh_path
      assert :ok == Compiler.validate_cir(resigned_proj)
    end
  end

  describe "SSRF, redirect bypass, favicon, magic bytes, streaming size cap, and trickle timeout (Probes F & G)" do
    test "blocks loopback, RFC1918, link-local/metadata, trailing-dot IPs, single-label hosts, and DNS-to-private" do
      blocked_urls = [
        "https://127.0.0.1/avatar.png",
        "https://127.0.0.1./avatar.png",
        "https://10.0.0.1/avatar.png",
        "https://172.16.0.5/avatar.png",
        "https://192.168.1.1/avatar.png",
        "https://169.254.169.254/latest/meta-data",
        "https://169.254.169.254./latest/meta-data",
        "https://[::1]/avatar.png",
        "https://[::ffff:127.0.0.1]/avatar.png",
        "https://localhost/avatar.png",
        "https://metadata/avatar.png",
        "https://metadata.internal/avatar.png",
        "https://service.cluster.local/avatar.png",
        "https://evil-internal.example/avatar.png",
        "https://evil-v6.example/avatar.png"
      ]

      for url <- blocked_urls do
        assert {:error, :ssrf_blocked} =
                 MediaCAS.ingest_url(url, resolver: PublicResolver),
               "expected SSRF block for #{url}"
      end
    end

    test "blocks HTTP, userinfo, non-443 ports, and all favicon/apple-touch-icon variants (Probe F)" do
      assert {:error, :invalid_url} =
               MediaCAS.ingest_url("http://avatars.githubusercontent.com/u/1",
                 resolver: PublicResolver
               )

      assert {:error, :invalid_url} =
               MediaCAS.ingest_url("https://user:pass@avatars.githubusercontent.com/u/1",
                 resolver: PublicResolver
               )

      assert {:error, :invalid_url} =
               MediaCAS.ingest_url("https://avatars.githubusercontent.com:8443/u/1",
                 resolver: PublicResolver
               )

      for fav <- [
            "https://avatars.githubusercontent.com/favicon.ico",
            "https://avatars.githubusercontent.com/favicon.png",
            "https://avatars.githubusercontent.com/favicon%2Eico",
            "https://avatars.githubusercontent.com/favicon.ico/",
            "https://avatars.githubusercontent.com/apple-touch-icon.png",
            "https://avatars.githubusercontent.com/static/apple-touch-icon.png"
          ] do
        assert {:error, :favicon_not_supported} =
                 MediaCAS.ingest_url(fav, resolver: PublicResolver),
               "expected favicon block for #{fav}"
      end
    end

    test "blocks HTTP redirects to prevent redirect-based SSRF" do
      for status <- [301, 302, 307, 308] do
        plug = fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "http://169.254.169.254/latest/meta-data")
          |> Plug.Conn.send_resp(status, "")
        end

        assert {:error, :redirect_blocked} =
                 MediaCAS.ingest_url("https://avatars.slack-edge.com/redirect",
                   resolver: PublicResolver,
                   http_options: [plug: plug]
                 )
      end
    end

    test "rejects SVG, HTML, disguised SVG, truncated 8-byte PNG, GIF/HTML polyglot, and HEIC masquerading as AVIF (Probe F)" do
      svg_plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/svg+xml")
        |> Plug.Conn.send_resp(200, @svg_bytes)
      end

      assert {:error, :unsupported_media_type} =
               MediaCAS.ingest_url("https://avatars.githubusercontent.com/u/svg",
                 resolver: PublicResolver,
                 http_options: [plug: svg_plug]
               )

      assert {:error, :invalid_magic_bytes} = MediaCAS.put_bytes(@svg_bytes, "image/png")

      # Truncated 8-byte PNG header
      assert {:error, :invalid_magic_bytes} =
               MediaCAS.put_bytes(<<0x89, "PNG\r\n", 0x1A, "\n">>, "image/png")

      # GIF/HTML polyglot
      polyglot = "GIF89a/*<script>alert(1)</script><svg onload=alert(1)>*/"
      assert {:error, :invalid_magic_bytes} = MediaCAS.put_bytes(polyglot, "image/gif")

      # HEIC (mif1 + heic, no avif/avis) masquerading as image/avif
      heic = <<24::big-32, "ftyp", "mif1", 0, 0, 0, 0, "mif1", "heic", "junk">>
      assert {:error, :invalid_magic_bytes} = MediaCAS.put_bytes(heic, "image/avif")
    end

    test "rejects payloads exceeding 2 MiB before full buffering" do
      oversized = @png_bytes <> :binary.copy(<<0>>, MediaCAS.max_bytes())

      big_plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/png")
        |> Plug.Conn.send_resp(200, oversized)
      end

      assert {:error, :too_large} =
               MediaCAS.ingest_url("https://avatars.githubusercontent.com/u/huge",
                 resolver: PublicResolver,
                 http_options: [plug: big_plug]
               )

      assert {:error, :too_large} = MediaCAS.put_bytes(oversized, "image/png")
    end

    test "enforces hard total deadline against slow trickle servers (Probe G)" do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listen)

      server_pid =
        spawn_link(fn ->
          case :gen_tcp.accept(listen, 2_000) do
            {:ok, sock} ->
              _ = :gen_tcp.recv(sock, 0, 2_000)

              _ =
                :gen_tcp.send(
                  sock,
                  "HTTP/1.1 200 OK\r\ncontent-type: image/png\r\ntransfer-encoding: chunked\r\n\r\n"
                )

              _ = :gen_tcp.send(sock, "1d\r\n" <> @png_bytes <> "\r\n")

              Enum.each(1..10, fn _ ->
                SystemsClock.sleep(150)
                _ = :gen_tcp.send(sock, "1\r\nx\r\n")
              end)

              _ = :gen_tcp.close(sock)

            _ ->
              :ok
          end
        end)

      on_exit(fn ->
        Process.exit(server_pid, :kill)
        :gen_tcp.close(listen)
      end)

      adapter =
        if function_exported?(Req.Finch, :run, 1),
          do: &Req.Finch.run/1,
          else: &Req.Steps.run_finch/1

      assert {:error, :timeout} =
               MediaCAS.ingest_url("https://avatars.githubusercontent.com/u/trickle",
                 resolver: PublicResolver,
                 total_timeout_ms: 350,
                 http_options: [
                   url: "http://127.0.0.1:#{port}/",
                   connect_options: [timeout: 350],
                   adapter: adapter
                 ]
               )
    end
  end

  describe "HomeWidgets.register_and_pin_view with prevalidated: true" do
    test "still stabilizes signed CAS paths to cas: refs on persisted CIR payload" do
      base_now = 1_800_000_001
      digest = String.duplicate("b", 64)
      {:ok, signed, _exp} = MediaCAS.sign_path(digest, "png", now: base_now, ttl_seconds: 300)

      jsx =
        ~s|<UI summary="Pinned"><Surface title="Team"><Item title="Alice" people={[{name: "Alice", src: "#{signed}"}]} /></Surface></UI>|

      assert {:ok, cir} = SalixStore.IntelligentUI.Compiler.compile(jsx)

      workspace_id = SalixStore.Ids.new_tenant_id()
      ui_ref = SystemsRuntime.Proc.uuid()

      assert {:ok, widget, _evicted} =
               SalixStore.HomeWidgets.register_and_pin_view(
                 workspace_id,
                 ui_ref,
                 cir,
                 %{"title" => "Team"},
                 prevalidated: true
               )

      assert widget["ui_ref"] == ui_ref

      # Projected widget payload is re-signed on read with /v1/comma/cas/ui/v1.<digest>.png.<exp>.<sig>
      widget_item = Enum.find(widget["ui_payload"]["nodes"], &(&1["type"] == "Item"))
      [%{"src" => resigned_src}] = widget_item["props"]["people"]
      assert String.starts_with?(resigned_src, "/v1/comma/cas/ui/v1.#{digest}.png.")

      # Query persisted DB row directly (bypassing get_ui_view/2) to verify stable cas: ref on disk
      import Ecto.Query

      raw_payload =
        from(v in "home_ui_views",
          where: v.workspace_id == ^workspace_id and v.ui_ref == ^ui_ref,
          select: v.ui_payload
        )
        |> SalixStore.Repo.one!()

      raw_item = Enum.find(raw_payload["nodes"], &(&1["type"] == "Item"))
      assert raw_item["props"]["people"] == [%{"name" => "Alice", "src" => "cas:#{digest}.png"}]
    end
  end
end
