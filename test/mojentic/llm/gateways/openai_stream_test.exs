defmodule Mojentic.LLM.Gateways.OpenAIStreamTest do
  use ExUnit.Case, async: false
  alias Mojentic.LLM.{Broker, CompletionConfig, Message}
  alias Mojentic.LLM.Gateways.{OpenAIChatCompletions, OpenAIStream}
  alias Mojentic.TestSupport.ChunkedTransport

  setup do
    previous = Application.get_env(:mojentic, :http_client)
    endpoint = System.get_env("OPENAI_API_ENDPOINT")
    timeout = System.get_env("OPENAI_TIMEOUT")
    Application.put_env(:mojentic, :http_client, Mojentic.HTTP.ReqClient)
    System.put_env("OPENAI_TIMEOUT", "1000")

    on_exit(fn ->
      Application.put_env(:mojentic, :http_client, previous)
      restore("OPENAI_API_ENDPOINT", endpoint)
      restore("OPENAI_TIMEOUT", timeout)
    end)

    :ok
  end

  test "real chunked HTTP makes one POST and proves completion with usage" do
    wire =
      event("{\"content\":") <>
        event(~s("ok","tool_calls":[]})) <>
        finish("stop") <>
        ~s(data: {"choices":[],"usage":{"total_tokens":12}}\n\n) <> "data: [DONE]\n\n"

    <<first::binary-size(19), rest::binary>> = wire
    serve([first, rest])
    events = Enum.to_list(stream())

    assert [
             {:content, _},
             {:content, _},
             {:completed,
              %{
                finish_reason: "stop",
                usage: %{"total_tokens" => 12},
                metadata: %{first_token_kind: :content}
              }}
           ] = events

    assert_receive {:transport_request, request}
    assert request =~ "POST /chat/completions"
    assert request =~ "\"stream\":true"
    assert request =~ "\"include_usage\":true"
    refute request =~ "\"tools\":"
    refute_received {:transport_request, _}
  end

  test "single-turn streaming forwards requested JSON mode in the in-process HTTP body" do
    serve([event("{}"), finish("stop"), "data: [DONE]\n\n"])
    config = CompletionConfig.new(response_format: %{type: :json_object})

    assert [{:content, "{}"}, {:completed, _}] =
             Enum.to_list(
               Broker.generate_stream_events(
                 Broker.new("gpt-4o", OpenAIChatCompletions),
                 [Message.user("JSON")],
                 config
               )
             )

    assert_receive {:transport_request, request}
    body = ChunkedTransport.request_body(request)
    assert body["response_format"] == %{"type" => "json_object"}
    refute Map.has_key?(body, "tools")
  end

  test "legacy streaming forwards an explicit JSON schema without executing tools" do
    serve([event("{}"), finish("stop"), "data: [DONE]\n\n"])
    schema = %{"type" => "object", "properties" => %{}}
    config = CompletionConfig.new(response_format: %{type: :json_object, schema: schema})

    assert ["{}", {:completed, _}] =
             Enum.to_list(
               Broker.generate_stream(
                 Broker.new("gpt-4o", OpenAIChatCompletions),
                 [Message.user("JSON")],
                 nil,
                 config
               )
             )

    assert_receive {:transport_request, request}
    body = ChunkedTransport.request_body(request)

    assert body["response_format"] == %{
             "type" => "json_schema",
             "json_schema" => %{"name" => "response", "schema" => schema}
           }

    refute Map.has_key?(body, "tools")
  end

  test "complete-looking JSON followed by EOF remains failed and retains content" do
    serve([event("{}")])

    assert [{:content, "{}"}, {:error, {:stream_error, {:incomplete_stream, nil}, evidence}}] =
             Enum.to_list(stream())

    assert evidence.metadata.first_token_kind == :content
    assert is_integer(evidence.metadata.request_duration_ms)
  end

  test "EOF after a finish reason and usage attaches that partial evidence" do
    wire =
      "data: " <>
        Jason.encode!(%{
          model: "gpt-4o-2024-08-06",
          choices: [%{delta: %{content: "{}"}, finish_reason: "stop"}]
        }) <>
        "\n\n" <> ~s(data: {"choices":[],"usage":{"total_tokens":12}}\n\n)

    assert [
             {:content, "{}"},
             {:error,
              {:incomplete_stream,
               %{
                 finish_reason: "stop",
                 usage: %{"total_tokens" => 12},
                 provider_model: "gpt-4o-2024-08-06",
                 metadata: nil
               }}}
           ] = Enum.to_list(OpenAIStream.events(fn -> {:ok, [{:data, wire}]} end))
  end

  test "a failed connection is a request failure" do
    assert [{:error, {:request_failed, :econnrefused}}] =
             Enum.to_list(OpenAIStream.events(fn -> {:error, :econnrefused} end))
  end

  test "halting after first chunk cancels in-process HTTP response" do
    serve([event("partial")], true)
    assert [{:content, "partial"}] = Enum.take(stream(), 1)
    assert_receive {:transport_closed, _}, 2000
  end

  test "cancelling the consumer process closes its in-process HTTP request" do
    serve([event("partial")], true)
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Enum.each(stream(), &send(owner, {:observed, &1}))
      end)

    assert_receive {:observed, {:content, "partial"}}, 2000
    Task.shutdown(task, :brutal_kill)
    assert_receive {:transport_closed, _}, 2000
  end

  test "HTTP errors are observable and are never retried" do
    serve([], false, 504)

    assert [{:error, {:stream_error, {:provider_error, %{status: 504}}, evidence}}] =
             Enum.to_list(stream())

    assert is_integer(evidence.metadata.request_duration_ms)
    refute Map.has_key?(evidence.metadata, :first_token_kind)
    assert_receive {:transport_request, _}
    refute_received {:transport_request, _}
  end

  test "injected transport timeout preserves partial response then cancels" do
    previous = Application.get_env(:mojentic, :monotonic_clock)
    Mox.set_mox_global()
    Mox.stub(Mojentic.MonotonicClockMock, :now, fn -> 42 end)
    Application.put_env(:mojentic, :monotonic_clock, Mojentic.MonotonicClockMock)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mojentic, :monotonic_clock, previous),
        else: Application.delete_env(:mojentic, :monotonic_clock)
    end)

    serve([event("partial")], :timeout)

    assert [
             {:content, "partial"},
             {:error, {:stream_error, {:request_failed, :timeout}, evidence}}
           ] =
             Enum.to_list(stream())

    assert evidence.metadata.first_token_kind == :content
    assert evidence.metadata.time_to_first_token_ms == 0
    assert evidence.metadata.request_duration_ms == 0
    assert_receive {:transport_closed, _}, 2000
  end

  test "missing finish proof, length exhaustion, malformed SSE and native tools fail closed" do
    for {wire, reason} <- [
          {"data: [DONE]\n\n",
           {:incomplete_completion,
            %{finish_reason: nil, usage: nil, provider_model: nil, metadata: nil}}},
          {finish("length") <> "data: [DONE]\n\n",
           {:incomplete_completion,
            %{finish_reason: "length", usage: nil, provider_model: nil, metadata: nil}}},
          {"data: invalid\n\n", :invalid_stream_event},
          {"data: {\"error\":{\"code\":\"timeout\"}}\n\n",
           {:provider_error, %{"code" => "timeout"}}},
          {"data: {\"choices\":[{\"delta\":{\"tool_calls\":[{}]}}]}\n\n", :unexpected_tool_calls}
        ] do
      assert [{:error, ^reason}] =
               Enum.to_list(OpenAIStream.events(fn -> {:ok, [{:data, wire}]} end))
    end
  end

  test "legacy string broker stream consumes the in-process HTTP stream once" do
    serve([event("one"), event("two"), finish("stop"), "data: [DONE]\n\n"])

    assert ["one", "two", {:completed, _}] =
             Enum.to_list(
               Broker.generate_stream(Broker.new("gpt-4o", OpenAIChatCompletions), [
                 Message.user("hello")
               ])
             )
  end

  test "malformed delta and provider evidence yield a terminal validation error" do
    for patch <- [
          %{choices: [%{delta: 7}]},
          %{choices: [%{delta: %{tool_calls: "bad"}}]},
          %{choices: [%{delta: %{tool_calls: [%{}, 7]}}]},
          %{model: 7},
          %{usage: 7},
          %{choices: [%{delta: %{}, finish_reason: 7}]}
        ] do
      object = Map.merge(%{choices: [%{delta: %{}}]}, patch)
      wire = "data: " <> Jason.encode!(object) <> "\n\n"

      assert [{:error, :invalid_stream_event}] =
               Enum.to_list(OpenAIStream.events(fn -> {:ok, [{:data, wire}]} end))
    end
  end

  defp stream do
    Broker.generate_stream_events(
      Broker.new("gpt-4o", OpenAIChatCompletions),
      [Message.user("hello")],
      CompletionConfig.new(max_tool_iterations: 0)
    )
  end

  defp serve(chunks, hold \\ false, status \\ 200) do
    start_supervised!({ChunkedTransport, {self(), chunks, hold, status}})
    assert_receive {:port, port}
    System.put_env("OPENAI_API_ENDPOINT", "http://127.0.0.1:#{port}")
  end

  defp event(content),
    do:
      "data: " <>
        Jason.encode!(%{choices: [%{delta: %{content: content}, finish_reason: nil}]}) <> "\n\n"

  defp finish(reason),
    do: "data: " <> Jason.encode!(%{choices: [%{delta: %{}, finish_reason: reason}]}) <> "\n\n"

  defp restore(key, nil), do: System.delete_env(key)
  defp restore(key, value), do: System.put_env(key, value)
end
