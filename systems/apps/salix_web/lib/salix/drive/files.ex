defmodule Salix.Drive.Files do
  require SystemsClock

  @moduledoc """
  The Synchronicity control-plane file API, driven with a group's Drive
  binding (`Salix.Drive.Handle`): one directory listing, one path's versions,
  a streamed download, a streamed upload, and a withdrawal, under
  `/api/orgs/<slug>/networks/<network>/browse/...`.

  What the API is, so callers do not expect more of it:

    * Reads answer from the member the control plane picks, usually a user's
      device, or `cloud-1` with the devices offline. A device has not seen a
      write until it syncs, so where a device and `cloud-1` both hold the
      space, a read also compares `cloud-1`'s view: `cloud-1` answers when its
      version is newer or the device has none. A failed answer from one of
      them is served by the other.
    * A write is published as `cloud-1`'s own version of the path. It never
      alters a version a user's device published; where one exists, both are
      visible (divergence) and the newest is selected. Devices see the write
      at their next anti-entropy round, not instantly.
    * A delete withdraws `cloud-1`'s version only. `still_published: true`
      means a user's device still asserts the path, and only that device can
      retract it. Neither that nor `withdrawn: false` is a failure.
    * Bytes per write are capped by the control plane (1 GiB by default), with
      `Content-Length` required, so a streamed upload must know its size.

  Every refusal is classified into one bounded vocabulary (`error/0`), whether
  it arrived as JSON or, from the file route, as plain `code: message`.
  """

  alias Salix.Drive.Handle

  @stream_supervisor Salix.Drive.Files.StreamSupervisor
  @read_timeout 60_000
  # How long a read waits for the second view. The control plane gives up on a
  # hung tunnel only after 15 s, and every read would wait for it.
  @hosted_view_timeout 5_000
  @write_timeout 600_000
  # Pages of one directory followed before a listing is cut short.
  @max_list_pages 50

  @type entry :: %{
          name: String.t(),
          path: String.t(),
          kind: String.t(),
          size: non_neg_integer(),
          mtime_ns: non_neg_integer(),
          versions: non_neg_integer(),
          origin: String.t(),
          root: String.t()
        }

  @type error ::
          {:error,
           :not_found
           | :auth
           | :browse_disabled
           | :hosting_disabled
           | :no_device_attached
           | :no_cloud_attached
           | :precondition
           | :too_large
           | :over_budget
           | {:retryable, term()}
           | {:invalid, term()}}

  @doc """
  The entries of one directory (`""` for the space root), every page followed
  up to a bound. Directories are `kind: "dir"`; a `tombstone` is a path whose
  selected version is a deletion.
  """
  @spec list(Handle.t(), String.t()) :: {:ok, [entry()]} | error()
  def list(%Handle{} = drive, path) when is_binary(path) do
    measured(fn ->
      case hosted_reader(drive) do
        {:ok, origin} ->
          merge_views(
            list_pages(drive, path, [], "", [], 0),
            list_pages(drive, path, hosted_view(origin), "", [], 0)
          )

        :none ->
          list_pages(drive, path, [], "", [], 0)
      end
    end)
  end

  @doc "Every version of one path, newest first as the control plane orders them."
  @spec stat(Handle.t(), String.t()) :: {:ok, %{versions: [map()]}} | error()
  def stat(%Handle{} = drive, path) when is_binary(path) do
    measured(fn -> versions(drive, path, []) end)
  end

  @doc """
  The bytes of one path, at most `max_bytes` of them. The third element says
  whether the file was longer than that; the download is cancelled at the cap
  rather than drained.
  """
  @spec read(Handle.t(), String.t(), pos_integer()) ::
          {:ok, binary(), boolean()} | error()
  def read(%Handle{} = drive, path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    measured(fn ->
      with {:ok, stream, _size} <- open_newest(drive, path) do
        collect_bounded(stream, max_bytes)
      end
    end)
  end

  @doc """
  A lazy stream of the bytes of one path, and its size. The download runs in its
  own unlinked process so callers may enumerate the stream from another process
  (such as a bounded worker task), and halting or exiting cancels it cleanly.
  """
  @spec stream(Handle.t(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer() | nil} | error()
  def stream(%Handle{} = drive, path) when is_binary(path) do
    measured(fn -> open_newest(drive, path) end)
  end

  @doc """
  Publishes `body` (a binary, or an enumerable of binaries totalling exactly
  `size` bytes) as `cloud-1`'s version of the path. Options: `if_none_match:
  true` to create only, `if_match: root` to replace only that selected version.
  """
  @spec write(Handle.t(), String.t(), iodata() | Enumerable.t(), non_neg_integer(), keyword()) ::
          {:ok, %{root: String.t(), size: non_neg_integer(), seq: non_neg_integer()}} | error()
  def write(%Handle{} = drive, path, body, size, opts \\ [])
      when is_binary(path) and is_integer(size) and size >= 0 and is_list(opts) do
    measured(fn ->
      headers =
        [{"content-length", Integer.to_string(size)}] ++
          if(opts[:if_none_match], do: [{"if-none-match", "*"}], else: []) ++
          case opts[:if_match] do
            root when is_binary(root) -> [{"if-match", "\"" <> root <> "\""}]
            _ -> []
          end

      case request(drive, :put, "browse/file",
             params: [space: drive.space, path: path],
             headers: headers,
             body: body,
             receive_timeout: @write_timeout
           ) do
        {:ok, %Req.Response{status: 200, body: %{"root" => root} = result}} ->
          {:ok,
           %{
             root: root,
             size: integer(result["size"], size),
             seq: integer(result["seq"], 0)
           }}

        {:ok, %Req.Response{status: 200}} ->
          {:error, {:invalid, :malformed_success_body}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end)
  end

  @doc "Withdraws `cloud-1`'s version of the path (see the module note)."
  @spec delete(Handle.t(), String.t()) ::
          {:ok, %{withdrawn: boolean(), still_published: boolean()}} | error()
  def delete(%Handle{} = drive, path) when is_binary(path) do
    measured(fn ->
      case request(drive, :delete, "browse/file", params: [space: drive.space, path: path]) do
        {:ok, %Req.Response{status: 200, body: %{} = body}} ->
          {:ok,
           %{
             withdrawn: body["withdrawn"] == true,
             still_published: body["still_published"] == true
           }}

        {:ok, %Req.Response{status: 200}} ->
          {:error, {:invalid, :malformed_success_body}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end)
  end

  @doc """
  Whether browsing is enabled, an attached reader holds the bound space,
  and the network has an attached write tunnel. A write still requires the
  hosted replica to hold the space. Network attachment alone does not prove
  that the bound space exists.
  """
  @spec status(Handle.t()) ::
          {:ok, %{browse_enabled: boolean(), attached: boolean(), writes: boolean()}} | error()
  def status(%Handle{} = drive) do
    measured(fn ->
      case request(drive, :get, "browse", []) do
        {:ok, %Req.Response{status: 200, body: %{} = body}} ->
          writes = body["writes"] || %{}

          {:ok,
           %{
             browse_enabled: body["enabled"] == true,
             attached: attached?(body, drive.space),
             writes: writes["enabled"] == true and writes["attached"] == true
           }}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end)
  end

  @doc """
  Maps a refusal to the bounded error vocabulary. Pure, so it is tested
  without a transport. `body` is the decoded JSON map, or the plain text the
  file route answers with (`code: message`).
  """
  @spec classify(non_neg_integer(), term()) :: term()
  def classify(status, body) do
    code = error_code(body)

    case {status, code} do
      {404, _} -> :not_found
      {status, _} when status in [401, 403] -> :auth
      {409, "browse-disabled"} -> :browse_disabled
      {409, "hosting-disabled"} -> :hosting_disabled
      {409, code} -> {:invalid, {:conflict, code}}
      {412, _} -> :precondition
      {413, _} -> :too_large
      {507, _} -> :over_budget
      {503, "no-cloud-attached"} -> :no_cloud_attached
      {503, "no-device-attached"} -> :no_device_attached
      # The download route returns this routing refusal without a code prefix.
      {503, "no attached daemon holds " <> _space} -> :no_device_attached
      {status, _} when status == 429 or status in 500..599 -> {:retryable, {:status, status}}
      {400, code} -> {:invalid, {:bad_request, code}}
      {status, _} -> {:invalid, {:unexpected_status, status}}
    end
  end

  # ---- transport ----

  defp request(%Handle{} = drive, method, route, opts) do
    {receive_timeout, opts} = Keyword.pop(opts, :receive_timeout, @read_timeout)
    {extra_headers, opts} = Keyword.pop(opts, :headers, [])

    options =
      [
        method: method,
        url: route_url(drive, route),
        headers: [{"authorization", "Bearer " <> drive.token} | extra_headers],
        receive_timeout: receive_timeout,
        retry: false
      ] ++ opts ++ drive.req_options

    Req.request(Req.new(options))
  end

  defp route_url(%Handle{} = drive, route) do
    drive.base_url <>
      "/api/orgs/" <>
      URI.encode(drive.org_slug) <>
      "/networks/" <> URI.encode(drive.network) <> "/" <> route
  end

  # The origin of the member that takes writes, when it and another member both
  # hold the space. With one holder, the control plane's pick is the only view.
  # `browse` is answered from the control plane's memory, without a tunnel hop.
  defp hosted_reader(drive) do
    case request(drive, :get, "browse", []) do
      {:ok,
       %Req.Response{
         status: 200,
         body: %{"devices" => devices, "writes" => %{"device" => writer}}
       }}
      when is_list(devices) and is_binary(writer) and writer != "" ->
        holders =
          Enum.filter(devices, fn device ->
            is_map(device) and is_list(device["spaces"]) and drive.space in device["spaces"]
          end)

        case {length(holders), Enum.find(holders, &(&1["device"] == writer))} do
          {count, %{"origin" => origin}} when count > 1 and is_binary(origin) and origin != "" ->
            {:ok, origin}

          _ ->
            :none
        end

      _ ->
        :none
    end
  end

  defp hosted_view(origin), do: [origin: origin, receive_timeout: @hosted_view_timeout]

  # The device's view, with what `cloud-1` holds that is newer or absent there.
  # A view that failed for a reason the other can answer is left out.
  defp merge_views({:ok, local}, {:ok, hosted}) do
    merged =
      Enum.reduce(hosted, Map.new(local, &{&1.path, &1}), fn entry, by_path ->
        Map.update(by_path, entry.path, entry, fn kept ->
          if entry.mtime_ns > kept.mtime_ns, do: entry, else: kept
        end)
      end)

    {:ok, merged |> Map.values() |> Enum.sort_by(& &1.path)}
  end

  defp merge_views({:ok, _local} = local, {:error, _reason}), do: local

  defp merge_views({:error, reason}, hosted) when reason in [:no_device_attached, :not_found],
    do: with_fallback_error(hosted, reason)

  defp merge_views({:error, {:retryable, _detail} = reason}, hosted),
    do: with_fallback_error(hosted, reason)

  defp merge_views({:error, _reason} = refused, _hosted), do: refused

  defp with_fallback_error({:ok, _entries} = hosted, _reason), do: hosted
  defp with_fallback_error({:error, _hosted_reason}, reason), do: {:error, reason}

  # Opens the path from `cloud-1` whenever the hosted replica is at least as
  # new as the device (or the device has none), avoiding slow device tunnels
  # for synced files. Falls back to the device when it has a strictly newer
  # copy, and if either reader fails, asks the other one.
  defp open_newest(drive, path) do
    case hosted_reader(drive) do
      {:ok, origin} ->
        {first, second} =
          if prefer_hosted?(drive, path, origin),
            do: {[origin: origin], []},
            else: {[], [origin: origin]}

        case open_stream(drive, path, first) do
          {:error, reason} = failed
          when reason in [:not_found, :no_device_attached] or
                 (is_tuple(reason) and elem(reason, 0) == :retryable) ->
            with {:error, _second_reason} <- open_stream(drive, path, second), do: failed

          opened ->
            opened
        end

      :none ->
        open_stream(drive, path, [])
    end
  end

  defp prefer_hosted?(drive, path, origin) do
    case {newest_mtime(drive, path, []), newest_mtime(drive, path, hosted_view(origin))} do
      {local, hosted} when is_integer(hosted) -> is_nil(local) or hosted > local
      _ -> false
    end
  end

  defp newest_mtime(drive, path, reader) do
    case versions(drive, path, reader) do
      {:ok, %{versions: [_ | _] = versions}} -> versions |> Enum.map(& &1.mtime_ns) |> Enum.max()
      _ -> nil
    end
  end

  defp versions(drive, path, reader) do
    {request_opts, params} = Keyword.split(reader, [:receive_timeout])

    case request(
           drive,
           :get,
           "browse/stat",
           [params: [space: drive.space, path: path] ++ params] ++ request_opts
         ) do
      {:ok, %Req.Response{status: 200, body: %{"versions" => versions}}}
      when is_list(versions) ->
        {:ok, %{versions: Enum.map(versions, &version/1)}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, classify(status, body)}

      {:error, reason} ->
        {:error, {:retryable, transport_reason(reason)}}
    end
  end

  defp list_pages(_drive, _path, _reader, _cursor, acc, @max_list_pages),
    do: {:ok, acc |> Enum.reverse() |> List.flatten()}

  defp list_pages(drive, path, reader, cursor, acc, page) do
    {request_opts, reader_params} = Keyword.split(reader, [:receive_timeout])

    params =
      [space: drive.space, path: path] ++
        reader_params ++ if(cursor == "", do: [], else: [cursor: cursor])

    case request(drive, :get, "browse/ls", [params: params] ++ request_opts) do
      {:ok, %Req.Response{status: 200, body: %{"entries" => entries} = body}}
      when is_list(entries) ->
        acc = [Enum.map(entries, &entry/1) | acc]

        case body["cursor"] do
          next when is_binary(next) and next != "" and next != cursor ->
            list_pages(drive, path, reader, next, acc, page + 1)

          _ ->
            {:ok, acc |> Enum.reverse() |> List.flatten()}
        end

      {:ok, %Req.Response{status: 200}} ->
        {:error, {:invalid, :malformed_success_body}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, classify(status, body)}

      {:error, reason} ->
        {:error, {:retryable, transport_reason(reason)}}
    end
  end

  # Opens the download in an unlinked owner process and hands back a lazy stream
  # over its chunks. Response headers have arrived when this returns, so a
  # refusal is classified here while the body can be consumed from any process
  # without cross-process mailbox stalls or `:shutdown` exits on cancellation.
  defp open_stream(drive, path, reader) do
    opener = SystemsRuntime.Proc.self()
    open_ref = SystemsRuntime.Proc.make_ref()
    timeout = read_timeout(drive)

    with {:ok, owner} <-
           start_stream_owner(fn ->
             stream_owner(drive, path, reader, opener, open_ref, timeout)
           end) do
      mon = SystemsRuntime.Proc.monitor(owner)

      SystemsClock.vreceive do
        {^open_ref, {:ok, {:body, body}, size}} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          {:ok, chunk_stream_body(body), size}

        {^open_ref, {:ok, :async, size}} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          {:ok, owner_chunk_stream(owner, timeout), size}

        {^open_ref, {:error, _} = error} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          error

        {:DOWN, ^mon, :process, ^owner, reason} ->
          {:error, {:retryable, {:stream_owner_down, reason}}}
      after
        timeout + 5_000 ->
          SystemsRuntime.Proc.exit(owner, :kill)

          SystemsClock.vreceive do
            {:DOWN, ^mon, :process, ^owner, _reason} -> :ok
          after
            1_000 -> SystemsRuntime.Proc.demonitor(mon, [:flush])
          end

          flush_open_reply(open_ref)
          {:error, {:retryable, :timeout}}
      end
    end
  end

  defp start_stream_owner(fun) do
    if SystemsRuntime.Proc.whereis(@stream_supervisor) do
      case SystemsRuntime.TaskSupervisor.start_child(@stream_supervisor, fun) do
        {:ok, pid} -> {:ok, pid}
        {:error, reason} -> {:error, {:retryable, {:stream_owner, reason}}}
      end
    else
      {:ok, SystemsRuntime.Proc.spawn(fun)}
    end
  end

  defp flush_open_reply(open_ref) do
    SystemsClock.vreceive do
      {^open_ref, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp stream_owner(drive, path, reader, opener, open_ref, timeout) do
    SystemsRuntime.Proc.trap_exit(true)
    opener_mon = SystemsRuntime.Proc.monitor(opener)

    case request(drive, :get, "browse/file",
           params: [space: drive.space, path: path] ++ reader,
           into: :self
         ) do
      {:ok, %Req.Response{status: 200, body: %Req.Response.Async{}} = response} ->
        SystemsRuntime.Proc.send(opener, {open_ref, {:ok, :async, content_length(response)}})
        serve_async_stream(response, opener_mon, opener, timeout)

      {:ok, %Req.Response{status: 200, body: body} = response} ->
        SystemsRuntime.Proc.demonitor(opener_mon, [:flush])
        reply = {:ok, {:body, body}, content_length(response)}
        SystemsRuntime.Proc.send(opener, {open_ref, reply})

      {:ok, %Req.Response{status: status} = response} ->
        text = drain_text(response, timeout)
        SystemsRuntime.Proc.demonitor(opener_mon, [:flush])
        SystemsRuntime.Proc.send(opener, {open_ref, {:error, classify(status, text)}})

      {:error, reason} ->
        SystemsRuntime.Proc.demonitor(opener_mon, [:flush])
        reply = {:error, {:retryable, transport_reason(reason)}}
        SystemsRuntime.Proc.send(opener, {open_ref, reply})
    end
  end

  defp serve_async_stream(response, watch_mon, watched_pid, timeout) do
    SystemsClock.vreceive do
      {:next, from, req_ref} ->
        {watch_mon, watched_pid} =
          if from == watched_pid do
            {watch_mon, watched_pid}
          else
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            {SystemsRuntime.Proc.monitor(from), from}
          end

        case next_chunks_from_req(response, watch_mon, watched_pid, timeout) do
          {:ok, data, :done} ->
            SystemsRuntime.Proc.send(from, {req_ref, {:ok, data, :done}})
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            :ok

          {:ok, data, :open} ->
            SystemsRuntime.Proc.send(from, {req_ref, {:ok, data, :open}})
            serve_async_stream(response, watch_mon, watched_pid, timeout)

          {:error, message} ->
            cancel_response(response)
            SystemsRuntime.Proc.send(from, {req_ref, {:error, message}})
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            :ok

          :stop ->
            cancel_response(response)
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            :ok
        end

      :cancel ->
        cancel_response(response)
        SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
        :ok

      {:DOWN, ^watch_mon, :process, ^watched_pid, _reason} ->
        cancel_response(response)
        :ok

      {:EXIT, _pid, _reason} ->
        serve_async_stream(response, watch_mon, watched_pid, timeout)
    after
      timeout ->
        cancel_response(response)
        SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
        :ok
    end
  end

  defp next_chunks_from_req(response, watch_mon, watched_pid, timeout) do
    SystemsClock.vreceive do
      :cancel ->
        :stop

      {:DOWN, ^watch_mon, :process, ^watched_pid, _reason} ->
        :stop

      message ->
        case Req.parse_message(response, message) do
          {:ok, parts} ->
            data = for {:data, chunk} <- parts, do: chunk

            if :done in parts do
              {:ok, data, :done}
            else
              drain_buffered_chunks(response, Enum.reverse(data))
            end

          {:error, reason} ->
            {:error, format_stream_error(reason)}

          :unknown ->
            next_chunks_from_req(response, watch_mon, watched_pid, timeout)
        end
    after
      timeout ->
        {:error, "synchronicity download stalled"}
    end
  end

  defp drain_buffered_chunks(%Req.Response{body: %Req.Response.Async{ref: ref}} = response, acc) do
    SystemsClock.vreceive do
      {^ref, _} = message ->
        case Req.parse_message(response, message) do
          {:ok, parts} ->
            data = for {:data, chunk} <- parts, do: chunk
            next_acc = Enum.reverse(data) ++ acc

            if :done in parts do
              {:ok, Enum.reverse(next_acc), :done}
            else
              drain_buffered_chunks(response, next_acc)
            end

          {:error, reason} ->
            {:error, format_stream_error(reason)}

          :unknown ->
            drain_buffered_chunks(response, acc)
        end
    after
      0 ->
        {:ok, Enum.reverse(acc), :open}
    end
  end

  defp drain_buffered_chunks(_response, acc), do: {:ok, Enum.reverse(acc), :open}

  defp owner_chunk_stream(owner, timeout) do
    Stream.resource(
      fn ->
        mon = SystemsRuntime.Proc.monitor(owner)
        {owner, mon, :open}
      end,
      fn
        {owner, mon, :done} ->
          {:halt, {owner, mon, :done}}

        {owner, mon, :open} ->
          req_ref = SystemsRuntime.Proc.make_ref()
          SystemsRuntime.Proc.send(owner, {:next, SystemsRuntime.Proc.self(), req_ref})

          SystemsClock.vreceive do
            {^req_ref, {:ok, data, state}} ->
              {data, {owner, mon, state}}

            {^req_ref, {:error, message}} ->
              raise message

            {:DOWN, ^mon, :process, ^owner, _reason} ->
              raise "synchronicity download terminated"
          after
            timeout + 5_000 ->
              raise "synchronicity download stalled"
          end
      end,
      fn {owner, mon, state} ->
        if state == :open, do: SystemsRuntime.Proc.send(owner, :cancel)
        SystemsRuntime.Proc.demonitor(mon, [:flush])
        :ok
      end
    )
  end

  # A non-async body (a test transport that answered whole) streams as one chunk.
  defp chunk_stream_body(body) when is_binary(body), do: [body]
  defp chunk_stream_body(body), do: [IO.iodata_to_binary(body)]

  defp direct_chunk_stream(%Req.Response{body: %Req.Response.Async{}} = response, timeout) do
    Stream.resource(
      fn -> {response, :open} end,
      fn
        {response, :open} -> next_direct_chunks(response, timeout)
        {response, :done} -> {:halt, {response, :done}}
      end,
      fn
        {response, :open} -> cancel_response(response)
        {_response, :done} -> :ok
      end
    )
  end

  defp next_direct_chunks(response, timeout) do
    SystemsClock.vreceive do
      message ->
        case Req.parse_message(response, message) do
          {:ok, parts} ->
            data = for {:data, chunk} <- parts, do: chunk
            state = if :done in parts, do: :done, else: :open
            {data, {response, state}}

          {:error, reason} ->
            raise format_stream_error(reason)

          :unknown ->
            next_direct_chunks(response, timeout)
        end
    after
      timeout ->
        raise "synchronicity download stalled"
    end
  end

  defp drain_text(%Req.Response{body: %Req.Response.Async{}} = response, timeout) do
    case collect_bounded(direct_chunk_stream(response, timeout), 64 * 1024) do
      {:ok, text, _truncated} -> text
      _ -> ""
    end
  end

  defp drain_text(%Req.Response{body: body}, _timeout), do: body

  defp cancel_response(response) do
    _ = Req.cancel_async_response(response)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp read_timeout(%Handle{req_options: req_options}) when is_list(req_options) do
    case Keyword.get(req_options, :receive_timeout, @read_timeout) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @read_timeout
    end
  end

  defp read_timeout(_drive), do: @read_timeout

  defp format_stream_error(%{__exception__: true, reason: :timeout}),
    do: "synchronicity download stalled"

  defp format_stream_error(:timeout),
    do: "synchronicity download stalled"

  defp format_stream_error(%{__exception__: true} = error) do
    case Exception.message(error) do
      "timeout" -> "synchronicity download stalled"
      message -> "synchronicity download failed: " <> message
    end
  end

  defp format_stream_error(reason),
    do: "synchronicity download failed: " <> inspect(reason)

  defp collect_bounded(stream, max_bytes) do
    {chunks, size, truncated} =
      Enum.reduce_while(stream, {[], 0, false}, fn chunk, {acc, size, _} ->
        size = size + byte_size(chunk)

        if size > max_bytes do
          {:halt, {[chunk | acc], size, true}}
        else
          {:cont, {[chunk | acc], size, false}}
        end
      end)

    body = acc_binary(chunks)

    if truncated or size > max_bytes,
      do: {:ok, binary_part(body, 0, max_bytes), true},
      else: {:ok, body, false}
  rescue
    error -> {:error, {:retryable, {:download, Exception.message(error)}}}
  end

  defp acc_binary(chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  defp content_length(response) do
    case Req.Response.get_header(response, "content-length") do
      [value | _] ->
        case Integer.parse(value) do
          {size, ""} when size >= 0 -> size
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Match browse_api.pick/3: a reader must advertise the requested space.
  # A newly provisioned cloud replica can be attached with no spaces.
  defp attached?(%{"devices" => devices}, space) when is_list(devices) do
    Enum.any?(devices, fn
      %{"spaces" => spaces} when is_list(spaces) -> space in spaces
      _ -> false
    end)
  end

  defp attached?(_body, _space), do: false

  # ---- shapes ----

  defp entry(%{} = raw) do
    %{
      name: string(raw["name"]),
      path: string(raw["path"]),
      kind: string(raw["kind"]),
      size: integer(raw["size"], 0),
      mtime_ns: integer(raw["mtime_ns"], 0),
      versions: integer(raw["versions"], 0),
      origin: string(raw["origin"]),
      root: string(raw["root"])
    }
  end

  defp version(%{} = raw) do
    %{
      root: string(raw["root"]),
      kind: string(raw["kind"]),
      size: integer(raw["size"], 0),
      mtime_ns: integer(raw["mtime_ns"], 0),
      seq: integer(raw["seq"], 0),
      attestors: List.wrap(raw["attestors"]) |> Enum.filter(&is_binary/1)
    }
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: ""

  defp integer(value, _default) when is_integer(value) and value >= 0, do: value
  defp integer(_value, default), do: default

  # JSON refusals carry `error.code`; the file route answers plain
  # `code: message`. Both come back as the bare code.
  defp error_code(%{"error" => %{"code" => code}}) when is_binary(code), do: code

  defp error_code(text) when is_binary(text) do
    case String.split(text, ":", parts: 2) do
      [code, _rest] -> String.trim(code)
      [code] -> String.trim(code)
    end
  end

  defp error_code(_body), do: nil

  defp transport_reason(%{__struct__: struct, reason: reason}), do: {struct, reason}
  defp transport_reason(%{__struct__: struct}), do: struct
  defp transport_reason(reason), do: reason

  # One bounded operation label for every file call; the outcome vocabulary
  # is `Salix.Telemetry`'s.
  defp measured(fun) do
    started_at = SystemsClock.monotonic_time()

    try do
      result = fun.()
      emit(outcome(result), started_at)
      result
    catch
      kind, reason ->
        emit("error", started_at)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp emit(outcome, started_at) do
    Salix.Telemetry.emit_operation(
      "salix_web",
      "drive_files",
      :salix,
      outcome,
      SystemsClock.monotonic_time() - started_at
    )
  end

  defp outcome({:ok, _}), do: "ok"
  defp outcome({:ok, _, _}), do: "ok"
  defp outcome({:error, :not_found}), do: "other"
  defp outcome({:error, :auth}), do: "rejected"
  defp outcome({:error, :precondition}), do: "conflict"
  defp outcome({:error, reason}) when reason in [:too_large, :over_budget], do: "rejected"

  defp outcome({:error, reason})
       when reason in [
              :browse_disabled,
              :hosting_disabled,
              :no_device_attached,
              :no_cloud_attached
            ],
       do: "unavailable"

  defp outcome({:error, {:retryable, _}}), do: "unavailable"
  defp outcome({:error, {:invalid, _}}), do: "rejected"
  defp outcome(_), do: "other"
end
