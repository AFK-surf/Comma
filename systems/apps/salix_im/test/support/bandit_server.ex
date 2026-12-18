defmodule SalixIM.TestSupport.BanditServer do
  @moduledoc false
  require SystemsRuntime.Proc

  @first_port 20_000
  @last_port 39_999
  @partitions 20
  @ports_per_partition div(@last_port - @first_port + 1, @partitions)
  @plug_first_port 40_000
  @plug_last_port 59_999
  @plug_port_state_key {__MODULE__, :next_plug_port}
  @plug_table :salix_im_in_process_plugs
  @plug_table_lock_key {__MODULE__, :plug_table}
  @adapter_lock_key {__MODULE__, :req_adapter}
  @shared_supervisor __MODULE__.SharedSupervisor
  @shared_lock_key {__MODULE__, :shared}
  @default_acceptors 2
  @shared_acceptors 4

  # Serves `plug` on a loopback port of its own; returns its base URL.
  def serve!(plug, opts \\ []) do
    port = start!(fn port -> {Bandit, plug: {plug, opts}, port: port} end)
    "http://127.0.0.1:#{port}"
  end

  # Serves a pure-REST `plug` in-process through `Req`'s adapter without
  # starting Bandit or binding a TCP socket; cleans up on test exit.
  # Intended for mocks called strictly through `Req` (no WebSockets, raw TCP,
  # or injected transport disconnects). Returns the synthetic loopback port.
  def start_plug!(plug, opts \\ []) do
    table = ensure_plug_table!()
    ensure_plug_adapter!()
    port = next_plug_port!()
    :ets.insert(table, {port, init_plug(plug, opts)})

    ExUnit.Callbacks.on_exit(fn ->
      if :ets.whereis(@plug_table) != :undefined do
        :ets.delete(@plug_table, port)
      end
    end)

    port
  end

  # In-process counterpart to `serve!/2`; returns the synthetic loopback base URL.
  def serve_plug!(plug, opts \\ []) do
    "http://127.0.0.1:#{start_plug!(plug, opts)}"
  end

  # Serves a stateless or registered-Agent pure-REST `plug` in-process for the
  # lifetime of the test BEAM (in-process counterpart to `serve_shared!/2`).
  def serve_shared_plug!(plug, opts \\ []) do
    key = {plug, opts}
    cache_key = {__MODULE__, :shared_plug_url, key}
    table = ensure_plug_table!()
    ensure_plug_adapter!()

    case SystemsRuntime.PersistentTerm.get(cache_key, nil) do
      {^table, url} when is_binary(url) ->
        url

      _ ->
        lock_id = {{@shared_lock_key, {:plug, key}}, SystemsRuntime.Proc.self()}

        case :global.trans(lock_id, fn ->
               table = ensure_plug_table!()

               case SystemsRuntime.PersistentTerm.get(cache_key, nil) do
                 {^table, url} when is_binary(url) ->
                   url

                 _ ->
                   port = next_plug_port!()
                   :ets.insert(table, {port, init_plug(plug, opts)})
                   url = "http://127.0.0.1:#{port}"
                   SystemsRuntime.PersistentTerm.put(cache_key, {table, url})
                   url
               end
             end) do
          :aborted -> raise "shared test plug allocation lock aborted"
          url -> url
        end
    end
  end

  @doc false
  def dispatch_plug_req(%Req.Request{} = request, fallback \\ &Req.Steps.run_finch/1) do
    with nil <- request.options[:plug],
         %URI{scheme: "http", host: host, port: port} when host in ["127.0.0.1", "localhost"] <-
           request.url,
         true <- is_integer(port),
         table when table != :undefined <- :ets.whereis(@plug_table),
         [{^port, {plug, init_opts}}] <- :ets.lookup(table, port) do
      run_in_process_plug(request, plug, init_opts, host, port)
    else
      _ -> run_adapter(fallback, request)
    end
  end

  defp run_adapter(adapter, request) when is_function(adapter, 1), do: adapter.(request)

  defp run_adapter({module, function, args}, request),
    do: apply(module, function, [request | args])

  defp init_plug(plug, opts) when is_function(plug, 2), do: {plug, opts}
  defp init_plug(plug, opts) when is_atom(plug), do: {plug, plug.init(opts)}

  defp call_plug(plug, conn, opts) when is_function(plug, 2), do: plug.(conn, opts)
  defp call_plug(plug, conn, opts) when is_atom(plug), do: plug.call(conn, opts)

  defp run_in_process_plug(request, plug, init_opts, host, port) do
    req_body =
      case request.body do
        iodata when is_binary(iodata) or is_list(iodata) -> IO.iodata_to_binary(iodata)
        nil -> ""
        enumerable -> enumerable |> Enum.to_list() |> IO.iodata_to_binary()
      end

    req_headers =
      for {name, values} <- request.headers, value <- List.wrap(values) do
        {String.downcase(to_string(name)), to_string(value)}
      end

    {conn_host, conn_port, req_headers} =
      case List.keyfind(req_headers, "host", 0) do
        {"host", value} ->
          {parsed_host, parsed_port} = parse_host_authority(value, host, port)
          {parsed_host, parsed_port, req_headers}

        nil ->
          {host, port, [{"host", "#{host}:#{port}"} | req_headers]}
      end

    uri =
      if request.url.path in [nil, ""] do
        %{request.url | path: "/"}
      else
        request.url
      end

    base_conn =
      request.method
      |> Plug.Test.conn(URI.to_string(uri), req_body)
      |> Map.replace!(:host, conn_host)
      |> Map.replace!(:port, conn_port)
      |> Map.replace!(:req_headers, req_headers)

    {_, %{ref: ref}} = base_conn.adapter

    {conn, sent_body} =
      try do
        conn = call_plug(plug, base_conn, init_opts)

        unless match?(%Plug.Conn{}, conn) do
          raise ArgumentError, "expected plug to return %Plug.Conn{}, got: #{inspect(conn)}"
        end

        conn = if conn.state == :set, do: Plug.Conn.send_resp(conn), else: conn

        if conn.state == :unset do
          raise ArgumentError, "expected in-process test plug #{inspect(plug)} to send a response"
        end

        {conn, drain_plug_messages(ref)}
      catch
        kind, reason ->
          _ = drain_plug_messages(ref)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    resp_body =
      cond do
        request.method == :head -> ""
        conn.state == :file and is_binary(sent_body) -> sent_body
        is_binary(conn.resp_body) -> conn.resp_body
        is_list(conn.resp_body) -> IO.iodata_to_binary(conn.resp_body)
        is_binary(sent_body) -> sent_body
        true -> ""
      end

    case request.into do
      nil ->
        response =
          Req.Response.new(
            status: conn.status,
            headers: conn.resp_headers,
            body: resp_body
          )

        {request, response}

      fun when is_function(fun, 2) ->
        response = Req.Response.new(status: conn.status, headers: conn.resp_headers)

        case fun.({:data, resp_body}, {request, response}) do
          {:cont, acc} ->
            acc

          {:halt, acc} ->
            acc

          other ->
            raise ArgumentError,
                  "expected {:cont, acc} or {:halt, acc} from Req :into callback, got: #{inspect(other)}"
        end

      :self ->
        raise ArgumentError,
              "in-process BanditServer.serve_plug! does not support Req into: :self; use BanditServer.serve!/2"

      collectable ->
        body =
          if conn.status == 200 do
            chunks = if resp_body == "", do: [], else: [resp_body]
            Enum.into(chunks, collectable)
          else
            resp_body
          end

        response = Req.Response.new(status: conn.status, headers: conn.resp_headers, body: body)
        {request, response}
    end
  end

  defp parse_host_authority(value, default_host, default_port) do
    case URI.parse("http://" <> String.trim(value)) do
      %URI{host: parsed_host, port: parsed_port}
      when is_binary(parsed_host) and parsed_host != "" ->
        parsed_host =
          if String.contains?(parsed_host, ":"), do: "[#{parsed_host}]", else: parsed_host

        {parsed_host, parsed_port || 80}

      _ ->
        {default_host, default_port}
    end
  end

  defp drain_plug_messages(ref) do
    drain_inform_messages(ref)

    sent_body =
      SystemsRuntime.Proc.receive do
        {^ref, {_status, _headers, body}} -> IO.iodata_to_binary(body)
      after
        0 -> nil
      end

    SystemsRuntime.Proc.receive do
      {:plug_conn, :sent} -> :ok
    after
      0 -> :ok
    end

    sent_body
  end

  defp drain_inform_messages(ref) do
    SystemsRuntime.Proc.receive do
      {^ref, _status, _headers} -> drain_inform_messages(ref)
    after
      0 -> :ok
    end
  end

  defp ensure_plug_table! do
    case :ets.whereis(@plug_table) do
      :undefined ->
        lock_id = {@plug_table_lock_key, SystemsRuntime.Proc.self()}

        case :global.trans(lock_id, fn ->
               case :ets.whereis(@plug_table) do
                 :undefined ->
                   sup = ensure_shared_supervisor!()

                   child_spec =
                     Supervisor.child_spec(
                       {Agent,
                        fn ->
                          :ets.new(@plug_table, [
                            :named_table,
                            :public,
                            :set,
                            read_concurrency: true
                          ])
                        end},
                       id: :plug_registry
                     )

                   case Supervisor.start_child(sup, child_spec) do
                     {:ok, _pid} -> :ok
                     {:error, {:already_started, _pid}} -> :ok
                     {:error, reason} -> raise "could not start plug registry: #{inspect(reason)}"
                   end

                   :ets.whereis(@plug_table)

                 ref ->
                   ref
               end
             end) do
          :aborted -> raise "in-process plug table lock aborted"
          ref -> ref
        end

      ref ->
        ref
    end
  end

  defp ensure_plug_adapter! do
    lock_id = {@adapter_lock_key, SystemsRuntime.Proc.self()}

    case :global.trans(lock_id, fn ->
           defaults = Req.default_options()
           current = Keyword.get(defaults, :adapter)

           cond do
             own_adapter?(current) ->
               :ok

             current in [nil, &Req.Steps.run_finch/1] ->
               Req.default_options(
                 Keyword.put(defaults, :adapter, &__MODULE__.dispatch_plug_req/1)
               )

               :ok

             true ->
               Req.default_options(
                 Keyword.put(defaults, :adapter, fn request ->
                   dispatch_plug_req(request, current)
                 end)
               )

               {:restore, defaults}
           end
         end) do
      :aborted ->
        raise "in-process plug Req adapter lock aborted"

      :ok ->
        :ok

      {:restore, defaults} ->
        ExUnit.Callbacks.on_exit(fn -> Req.default_options(defaults) end)
        :ok
    end
  end

  defp own_adapter?(adapter) when is_function(adapter, 1) do
    adapter == (&__MODULE__.dispatch_plug_req/1) or
      Function.info(adapter, :module) == {:module, __MODULE__}
  end

  defp own_adapter?(_), do: false

  defp next_plug_port! do
    lock_id = {@plug_port_state_key, SystemsRuntime.Proc.self()}

    case :global.trans(lock_id, fn ->
           port = SystemsRuntime.PersistentTerm.get(@plug_port_state_key, @plug_first_port)

           if port > @plug_last_port do
             raise "in-process plug port range #{@plug_first_port}..#{@plug_last_port} exhausted"
           end

           SystemsRuntime.PersistentTerm.put(@plug_port_state_key, port + 1)
           port
         end) do
      :aborted -> raise "in-process plug port allocation lock aborted"
      port -> port
    end
  end

  # Serves a stateless or registered-Agent `plug` on one persistent loopback
  # listener per `{plug, opts}` for the lifetime of the test BEAM (intended for
  # `async: false` tests using `SystemsClock.Case`). Because the listener never
  # exits, Req's connection pool reuses keep-alive sockets safely across tests
  # while each test still resets its mock Agent/env/token-cache state.
  def serve_shared!(plug, opts \\ []) do
    key = {plug, opts}
    cache_key = {__MODULE__, :shared_url, key}
    sup_pid = SystemsRuntime.Proc.whereis(@shared_supervisor)

    case SystemsRuntime.PersistentTerm.get(cache_key, nil) do
      {^sup_pid, url} when is_pid(sup_pid) and is_binary(url) ->
        url

      _ ->
        lock_id = {@shared_lock_key, SystemsRuntime.Proc.self()}

        case :global.trans(lock_id, fn ->
               sup_pid = ensure_shared_supervisor!()

               case SystemsRuntime.PersistentTerm.get(cache_key, nil) do
                 {^sup_pid, url} when is_binary(url) ->
                   url

                 _ ->
                   port = start_shared_child!(key, plug, opts)
                   url = "http://127.0.0.1:#{port}"
                   SystemsRuntime.PersistentTerm.put(cache_key, {sup_pid, url})
                   url
               end
             end) do
          :aborted -> raise "shared test Bandit allocation lock aborted"
          url -> url
        end
    end
  end

  # Req pools connections by destination. Reusing a port after a per-test
  # Bandit exits can route a later request through that stale local pool.
  # Keep every mock destination unique for the lifetime of the test BEAM.
  def start!(spec_fun) when is_function(spec_fun, 1) do
    port = next_port!()

    {Bandit, opts} = spec_fun.(port)
    # Bind the same address used by test requests. On macOS a wildcard bind can
    # coexist with another listener on loopback and send requests to that daemon.
    spec = {Bandit, normalize_opts(opts, @default_acceptors)}

    case ExUnit.Callbacks.start_supervised(spec, id: {:bandit, port}) do
      {:ok, _pid} ->
        port

      {:error, {{:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}, _child}} ->
        # An unrelated local daemon may hold one port inside the range
        # (observed: cloudflared listening on 20307). Skip it and keep
        # allocating; the counter never reuses the skipped port.
        start!(spec_fun)

      {:error, reason} ->
        raise "could not bind test Bandit on port #{port}: #{inspect(reason)}"
    end
  end

  defp normalize_opts(opts, default_acceptors) do
    ti_opts =
      opts
      |> Keyword.get(:thousand_island_options, [])
      |> Keyword.put_new(:num_acceptors, default_acceptors)
      |> Keyword.put_new(:shutdown_timeout, 0)

    opts
    |> Keyword.put(:ip, {127, 0, 0, 1})
    |> Keyword.put_new(:startup_log, false)
    |> Keyword.put(:thousand_island_options, ti_opts)
  end

  defp ensure_shared_supervisor! do
    case SystemsRuntime.Proc.whereis(@shared_supervisor) do
      pid when is_pid(pid) ->
        pid

      nil ->
        pid =
          case Supervisor.start_link([], strategy: :one_for_one, name: @shared_supervisor) do
            {:ok, pid} -> pid
            {:error, {:already_started, pid}} -> pid
          end

        # Unlink from the calling test process and sync so SystemsClock.Case sees
        # a named, unlinked node-level supervisor and leaves its children alone.
        SystemsRuntime.Proc.unlink(pid)
        _ = Supervisor.which_children(pid)
        pid
    end
  end

  defp start_shared_child!(key, plug, opts) do
    port = next_port!()

    child_spec =
      Supervisor.child_spec(
        {Bandit, normalize_opts([plug: {plug, opts}, port: port], @shared_acceptors)},
        id: {:shared_bandit, key}
      )

    case Supervisor.start_child(@shared_supervisor, child_spec) do
      {:ok, _pid} ->
        port

      {:error, {{:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}, _child}} ->
        start_shared_child!(key, plug, opts)

      {:error, reason} ->
        raise "could not bind shared test Bandit on port #{port}: #{inspect(reason)}"
    end
  end

  # Concurrent Mix partitions share the host's TCP namespace, but each BEAM
  # has its own counter. Standalone runs and custom partition IDs use the
  # full range and rely on the same bind retry as for unrelated listeners.
  def port_range(partition) do
    case Integer.parse(partition || "") do
      {id, ""} when id in 1..@partitions ->
        first = @first_port + (id - 1) * @ports_per_partition
        first..(first + @ports_per_partition - 1)

      _ ->
        @first_port..@last_port
    end
  end

  defp next_port! do
    range = port_range(System.get_env("MIX_TEST_PARTITION"))
    next_port!({__MODULE__, :next_port}, range)
  end

  def next_port!(key, first..last//1) do
    lock_id = {key, SystemsRuntime.Proc.self()}

    case :global.trans(lock_id, fn ->
           port = SystemsRuntime.PersistentTerm.get(key, first)

           if port > last do
             raise "test Bandit port range #{first}..#{last} exhausted"
           end

           SystemsRuntime.PersistentTerm.put(key, port + 1)
           port
         end) do
      :aborted -> raise "test Bandit port allocation lock aborted"
      port -> port
    end
  end
end
