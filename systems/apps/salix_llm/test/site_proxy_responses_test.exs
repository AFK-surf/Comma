defmodule SalixLlm.SiteProxyResponsesTest do
  @moduledoc "How a Responses answer ends, as a chat completion."
  use ExUnit.Case, async: true

  alias SalixLlm.SiteProxy

  @response %{
    "id" => "resp_1",
    "status" => "incomplete",
    "incomplete_details" => %{"reason" => "max_output_tokens"},
    "output" => [
      %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "Hel"}]}
    ],
    "usage" => %{"input_tokens" => 7, "output_tokens" => 3, "total_tokens" => 10}
  }
  @request %{messages: [%{"role" => "user", "content" => "hi"}]}

  test "a cut-off stream reports its usage and why it ended" do
    transport =
      stream([%{"type" => "response.incomplete", "response" => @response}], "\n\n", & &1)

    {:ok, chunks} = Agent.start_link(fn -> [] end)
    on_chunk = fn chunk -> Agent.update(chunks, &[chunk | &1]) end

    assert {:ok, %{"prompt_tokens" => 7, "completion_tokens" => 3}} =
             SiteProxy.stream(llm(transport), @request, on_chunk)

    assert [%{"choices" => [%{"finish_reason" => "length"}]}] = Agent.get(chunks, & &1)
  end

  test "a cut-off answer says why it ended" do
    transport = fn _url, _opts -> {:ok, Req.Response.new(status: 200, body: @response)} end

    assert {:ok, %{"choices" => [%{"finish_reason" => "length"}]}} =
             SiteProxy.complete(llm(transport), @request)
  end

  test "a stream succeeds only when the provider said the answer is complete" do
    text = %{"type" => "response.output_text.delta", "delta" => "Hel"}
    completed = %{"type" => "response.completed", "response" => @response}
    error = %{"message" => "overloaded"}

    failed = %{
      "type" => "response.failed",
      "response" => Map.put(@response, "error", error)
    }

    usage = %{"prompt_tokens" => 7, "completion_tokens" => 3, "total_tokens" => 10}
    broken = fn {:ok, resp} -> {:error, :closed, resp} end

    for {events, finish, expected} <- [
          {[text], & &1, {:error, {:stream_error, :incomplete}, nil}},
          {[text, completed], & &1, {:ok, usage}},
          {[text, failed], & &1, {:error, {:stream_error, error}, usage}},
          {[text], broken, {:error, :closed, nil}},
          {[text, failed], broken, {:error, :closed, usage}},
          {[text, completed], broken, {:ok, usage}}
        ],
        # The last event may come with no line end after it.
        line_end <- ["\n\n", ""] do
      transport = stream(events, line_end, finish)
      assert SiteProxy.stream(llm(transport), @request, fn _chunk -> :ok end) == expected
    end
  end

  test "a caller that asks gets a failed answer as an error with its usage" do
    body = Map.merge(@response, %{"status" => "failed", "error" => %{"message" => "overloaded"}})
    transport = fn _url, _opts -> {:ok, Req.Response.new(status: 200, body: body)} end

    assert {:error,
            {:failed_answer, %{"message" => "overloaded"},
             %{"prompt_tokens" => 7, "completion_tokens" => 3}}} =
             SiteProxy.complete(llm(transport), @request, fail_on_error: true)
  end

  test "the body of a refused stream is kept up to 64 KiB" do
    limit = 65_536

    for {sizes, kept} <- [
          {[10, 20], 30},
          {[limit + 1], limit},
          {[limit - 1, 2], limit},
          {[limit, 5, 5], limit}
        ] do
      transport = fn _url, opts ->
        acc = {Req.new(), Req.Response.new(status: 400)}

        {_req, resp} =
          Enum.reduce(sizes, acc, fn size, acc ->
            {:cont, acc} = opts[:into].({:data, String.duplicate("a", size)}, acc)
            acc
          end)

        {:ok, resp}
      end

      assert {:error, {:http, 400, body}, nil} =
               SiteProxy.stream(llm(transport), @request, fn _chunk -> :ok end)

      assert byte_size(body) == kept
    end
  end

  defp stream(events, line_end, finish) do
    fn _url, opts ->
      data = Enum.map_join(events, "\n\n", &("data: " <> Jason.encode!(&1))) <> line_end
      acc = {Req.new(), Req.Response.new(status: 200)}
      {:cont, {_req, resp}} = opts[:into].({:data, data}, acc)
      finish.({:ok, resp})
    end
  end

  defp llm(transport) do
    %{
      "protocol" => "responses",
      "base_url" => "https://llm.example.test/v1",
      "api_key" => "sk-test",
      "model" => "test-model",
      "transport" => transport
    }
  end
end
