defmodule Mojentic.LLM.OpenAIResponsesWireTest do
  # The rules of OPENAI-RESPONSES.md for ordinary requests, asserted on the
  # request that leaves the gateway and on the public result.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mojentic.TestSupport.OpenAIResponsesFixtures

  alias Mojentic.LLM.{
    Broker,
    ChatSession,
    CompletionConfig,
    CompletionError,
    GatewayResponse,
    Message,
    NativeItems,
    ToolCall
  }

  alias Mojentic.LLM.Gateways.{OMLX, Ollama, OpenAI, OpenAIChatCompletions}
  alias Mojentic.TestSupport.OpenAIResponsesFixtures.LookupBalance
  alias Mojentic.Tracer.TracerSystem

  @moduletag capture_log: true
  @model "gpt-6.2-sol"
  @hello [Message.user("hello")]

  defp complete(server_response, messages \\ @hello, tools \\ nil, config \\ []) do
    server = start_transport([server_response])
    result = OpenAI.complete(@model, messages, tools, CompletionConfig.new(config))
    {result, server}
  end

  defp sent(messages, tools \\ nil, config \\ []) do
    {{:ok, _}, server} = complete(http(response("tool_round_3")), messages, tools, config)
    [body] = bodies(server)
    body
  end

  defp tool_rounds, do: Enum.map(1..3, &http(response("tool_round_#{&1}")))
  defp tool, do: %LookupBalance{owner: self()}
  defp native(items), do: %NativeItems{api: "openai_responses", model: @model, items: items}

  describe "selecting the API" do
    test "the default gateway sends to /responses under the configured base URL" do
      {{:ok, _}, server} = complete(http(response("tool_round_3")))
      assert [request] = requests(server)
      assert String.starts_with?(request, "POST /v1/responses HTTP/1.1\r\n")
      assert request =~ ~r/authorization: Bearer key/i
      assert body(request) == %{"model" => @model, "input" => input("hello"), "store" => false}
    end

    test "Chat Completions, when selected, sends its own body to /chat/completions" do
      answer = %{choices: [%{message: %{content: "hi"}, finish_reason: "stop"}]}
      server = start_transport([http(answer)])

      assert {:ok, %{content: "hi", native_items: nil}} =
               OpenAIChatCompletions.complete("gpt-4o", @hello, nil, %CompletionConfig{})

      assert [request] = requests(server)
      assert path(request) == "/v1/chat/completions"

      assert body(request) == %{
               "model" => "gpt-4o",
               "messages" => [%{"role" => "user", "content" => "hello"}]
             }
    end

    for status <- [400, 404] do
      test "HTTP #{status} is the result, and the request is not sent to the other API" do
        failure = response("error_orphan_tool_output")
        {result, server} = complete(http(failure, unquote(status)))
        assert {:error, {:http_error, unquote(status), body}} = result
        assert Jason.decode!(body) == failure
        assert [_only_one] = requests(server)
      end
    end
  end

  test "both OpenAI gateways share embeddings, model listing and context windows" do
    answers = [%{data: [%{embedding: [3.0, 4.0]}]}, %{data: [%{id: "gpt-6.2-sol"}]}]
    server = start_transport(Enum.map(answers ++ answers, &http/1))

    for gateway <- [OpenAI, OpenAIChatCompletions] do
      assert gateway.calculate_embeddings("hello", nil) == {:ok, [0.6, 0.8]}
      assert gateway.get_available_models() == {:ok, ["gpt-6.2-sol"]}
      assert {:ok, _} = gateway.get_model_context_window("gpt-4o")
    end

    paths = ["/v1/embeddings", "/v1/models"]
    assert Enum.map(requests(server), &path/1) == paths ++ paths
  end

  test "a transport failure is a request failure" do
    assert {{:error, {:request_failed, _}}, _} = complete({:error, :econnrefused})
  end

  describe "request controls" do
    for {config, expected} <- [
          {[], %{}},
          {[max_tokens: 6000], %{"max_output_tokens" => 6000}},
          {[max_tokens: 1], %{"max_output_tokens" => 1}},
          {[temperature: 0], %{"temperature" => 0}},
          {[temperature: 0.5, top_p: 0.1], %{"temperature" => 0.5, "top_p" => 0.1}},
          {[top_k: 4, num_ctx: 100], %{}},
          {[reasoning_effort: :disabled], %{"reasoning" => %{"effort" => "none"}}},
          {[reasoning_effort: :low], %{"reasoning" => %{"effort" => "low"}}},
          {[reasoning_effort: :medium], %{"reasoning" => %{"effort" => "medium"}}},
          {[reasoning_effort: :high], %{"reasoning" => %{"effort" => "high"}}},
          {[reasoning_effort: :xhigh], %{"reasoning" => %{"effort" => "xhigh"}}},
          {[preserve_reasoning: true], %{}},
          {[response_format: %{type: :text}], %{"text" => %{"format" => %{"type" => "text"}}}},
          {[response_format: %{type: :json_object}],
           %{"text" => %{"format" => %{"type" => "json_object"}}}},
          {[response_format: %{type: :json_object, schema: %{type: "object"}}],
           %{
             "text" => %{
               "format" => %{
                 "type" => "json_schema",
                 "name" => "response",
                 "schema" => %{"type" => "object"},
                 "strict" => false
               }
             }
           }}
        ] do
      @config config
      @expected expected
      test "#{inspect(config)} adds #{inspect(Map.keys(expected))}" do
        base = %{"model" => @model, "input" => input("hello"), "store" => false}
        assert sent(@hello, nil, @config) == Map.merge(base, @expected)
      end
    end

    test "every control is sent for a model that the library does not know" do
      config =
        CompletionConfig.new(
          max_tokens: 5,
          temperature: 0.2,
          top_p: 0.3,
          reasoning_effort: :xhigh
        )

      server = start_transport(List.duplicate(http(response("tool_round_3")), 3))

      [known | others] =
        for model <- [@model, "gpt-3.5-turbo", "unheard-of"] do
          {:ok, _} = OpenAI.complete(model, @hello, [tool()], config)
          server |> bodies() |> List.last() |> Map.delete("model")
        end

      assert Enum.all?(others, &(&1 == known))
      assert known["tools"] != nil and known["temperature"] == 0.2
    end

    test "the tool descriptor is flat and has strict false" do
      assert sent(@hello, [tool()])["tools"] == request("tool_round_1")["tools"]
    end

    test "a descriptor's own strict value is sent" do
      defmodule StrictTool do
        @behaviour Mojentic.LLM.Tools.Tool
        @impl true
        def run(_tool, _args), do: {:ok, nil}

        @impl true
        def descriptor do
          %{
            type: "function",
            function: %{name: "strict", description: "d", parameters: %{}, strict: true}
          }
        end
      end

      assert [%{"name" => "strict", "strict" => true, "type" => "function"}] =
               sent(@hello, [StrictTool])["tools"]
    end

    for {name, config, reason} <- [
          {"enabled effort", [reasoning_effort: :enabled],
           :unsupported_openai_reasoning_controls},
          {"unknown effort", [reasoning_effort: :max], :invalid_reasoning_controls}
        ] do
      @config config
      @reason reason
      test "#{name} fails on both APIs before any request" do
        server = start_transport([])
        config = CompletionConfig.new(@config)

        for gateway <- [OpenAI, OpenAIChatCompletions] do
          assert gateway.complete(@model, @hello, nil, config) == {:error, @reason}
          assert gateway.complete_object(@model, @hello, %{}, config) == {:error, @reason}

          assert Enum.to_list(gateway.complete_stream(@model, @hello, nil, config)) ==
                   [{:error, @reason}]

          assert Enum.to_list(gateway.complete_stream_events(@model, @hello, config)) ==
                   [{:error, @reason}]
        end

        assert requests(server) == []
      end
    end
  end

  describe "messages" do
    test "system and user text keep their order and roles" do
      messages = [Message.system("Be brief."), Message.user("hello")]

      assert sent(messages)["input"] == [
               %{"role" => "system", "content" => "Be brief."},
               %{"role" => "user", "content" => "hello"}
             ]
    end

    test "an image is an input_image with a data URL" do
      [%{"content" => [%{"text" => text}, %{"image_url" => url}]}] = request("image")["input"]
      "data:image/png;base64," <> encoded = url
      path = Path.join(System.tmp_dir!(), "mojentic-#{System.unique_integer([:positive])}.png")
      File.write!(path, Base.decode64!(encoded))
      on_exit(fn -> File.rm(path) end)

      {{:ok, %{content: "Red."}}, server} =
        complete(http(response("image")), [%{Message.user(text) | image_paths: [path]}])

      assert [%{"input" => input}] = bodies(server)
      assert input == request("image")["input"]
    end

    test "an image URL is sent as it is" do
      url = "https://example.com/pixel.png"

      assert [%{"content" => content}] =
               sent([%Message{role: :user, image_paths: [url]}])["input"]

      assert content == [%{"type" => "input_image", "image_url" => url}]
    end

    test "an assistant message without native items is text and then its calls" do
      call = %ToolCall{id: "call_1", name: "count", arguments: %{"n" => 1}}

      messages = [
        %Message{role: :assistant, content: "Counting.", tool_calls: [call]},
        %Message{role: :tool, content: "2", tool_calls: [call]},
        %Message{role: :assistant, content: nil, tool_calls: [call]}
      ]

      function_call = %{
        "type" => "function_call",
        "call_id" => "call_1",
        "name" => "count",
        "arguments" => ~s({"n":1})
      }

      assert sent(messages)["input"] == [
               %{"role" => "assistant", "content" => "Counting."},
               function_call,
               %{"type" => "function_call_output", "call_id" => "call_1", "output" => "2"},
               function_call
             ]
    end

    test "native items replace content and tool calls, unknown types and fields included" do
      items = [
        %{"type" => "hologram", "beam" => [1.5, nil, %{"x" => "é"}]},
        %{"type" => "message", "role" => "assistant", "phase" => "final_answer", "content" => []}
      ]

      message = %{Message.assistant("not sent") | native_items: native(items)}
      assert sent([message])["input"] == items
    end

    test "unknown output items come back unchanged in the next request" do
      hologram = %{"type" => "hologram", "beam" => %{"unknown" => [1, nil]}}
      first = Map.update!(response("tool_round_1"), "output", &[hologram | &1])
      server = start_transport([http(first), http(response("tool_round_3"))])
      assert {:ok, _} = Broker.generate(Broker.new(@model, OpenAI), @hello, [tool()])
      [_, second] = bodies(server)
      assert Enum.slice(second["input"], 1, 3) == first["output"]
    end

    test "native items of another API are ignored" do
      other = %NativeItems{api: "other", model: "m", items: [%{"type" => "secret"}]}

      assert sent([%{Message.assistant("text") | native_items: other}])["input"] ==
               [%{"role" => "assistant", "content" => "text"}]
    end

    test "native items are sent when the model has changed" do
      items = response("tool_round_3")["output"]
      other_model = %{native(items) | model: "gpt-6.3-astra"}
      assert sent([%{Message.assistant("x") | native_items: other_model}])["input"] == items
    end

    for {name, damage} <- [
          {"absent", quote(do: &Map.delete(&1, "encrypted_content"))},
          {"null", quote(do: &Map.put(&1, "encrypted_content", nil))},
          {"empty", quote(do: &Map.put(&1, "encrypted_content", ""))}
        ] do
      test "retained reasoning whose encrypted_content is #{name} fails before any request" do
        server = start_transport([])
        [reasoning, call] = response("tool_round_1")["output"]
        items = native([unquote(damage).(reasoning), call])
        messages = [%{Message.assistant("x") | native_items: items}]
        config = %CompletionConfig{}
        expected = {:error, :missing_encrypted_reasoning}

        assert OpenAI.complete(@model, messages, nil, config) == expected
        assert OpenAI.complete_object(@model, messages, %{}, config) == expected
        assert Enum.to_list(OpenAI.complete_stream_events(@model, messages, config)) == [expected]

        assert Enum.to_list(Broker.generate_stream(Broker.new(@model, OpenAI), messages)) ==
                 [expected]

        assert requests(server) == []
      end
    end
  end

  describe "a tool loop" do
    test "sends every captured item back unchanged and in order, and runs each tool once" do
      server = start_transport(tool_rounds())
      broker = Broker.new(@model, OpenAI)
      config = CompletionConfig.new(max_tokens: 6000, reasoning_effort: :high)

      assert {:ok, text} = Broker.generate(broker, [Message.user(prompt())], [tool()], config)
      assert text =~ "48,211 cents"

      expected = Enum.map(1..3, &request("tool_round_#{&1}"))
      assert Enum.map(bodies(server), & &1["input"]) == Enum.map(expected, & &1["input"])

      for {body, capture} <- Enum.zip(bodies(server), expected) do
        assert Map.delete(body, "reasoning") == Map.delete(capture, "reasoning")
        assert body["reasoning"] == %{"effort" => "high"}
      end

      assert_received {:balance_looked_up, 1153}
      assert_received {:balance_looked_up, 857}
      refute_received {:balance_looked_up, _}
    end

    test "the request comparison detects each item that is lost, moved or changed" do
      server = start_transport(tool_rounds())
      {:ok, _} = Broker.generate(Broker.new(@model, OpenAI), [Message.user(prompt())], [tool()])
      actual = server |> bodies() |> List.last() |> Map.fetch!("input")
      expected = request("tool_round_3")["input"]
      assert actual == expected

      for {%{"id" => _} = item, index} <- Enum.with_index(expected) do
        refute actual == List.delete_at(expected, index)
        refute actual == expected |> List.delete_at(index) |> List.insert_at(-1, item)

        for field <- Map.keys(item) do
          refute actual == List.replace_at(expected, index, Map.delete(item, field))
          refute actual == List.replace_at(expected, index, Map.put(item, field, "altered"))
        end
      end
    end

    test "a call that has no tool to run is not kept in a session without its output" do
      server = start_transport([http(response("tool_round_1")), http(response("tool_round_3"))])
      session = ChatSession.new(Broker.new(@model, OpenAI))
      {:ok, "", session} = ChatSession.send(session, "hello", preserve_reasoning: true)
      {:ok, _, _} = ChatSession.send(session, "Thanks", preserve_reasoning: true)

      assert [_system | input] = server |> bodies() |> List.last() |> Map.fetch!("input")
      assert input == input("hello") ++ input("Thanks")
    end

    test "an incomplete response that contains a function call runs no tool" do
      server = start_transport([http(constructed_incomplete_tool_call())])
      broker = Broker.new(@model, OpenAI)

      assert Broker.generate(broker, @hello, [tool()]) ==
               {:error, {:incomplete_completion, "length"}}

      refute_received {:balance_looked_up, _}
      assert [_only_one] = requests(server)
    end
  end

  describe "responses" do
    test "a completed tool round has calls, native items, usage and metadata" do
      fixture = response("tool_round_1")
      {{:ok, result}, _} = complete(http(fixture))
      [_, %{"call_id" => call_id}] = fixture["output"]

      assert result == %GatewayResponse{
               content: nil,
               tool_calls: [
                 %ToolCall{id: call_id, name: "lookup_balance", arguments: %{"account" => 1153}}
               ],
               finish_reason: "tool_calls",
               model: fixture["model"],
               usage: fixture["usage"],
               metadata: %{"id" => fixture["id"], "status" => "completed"},
               native_items: native(fixture["output"])
             }
    end

    test "text from every message item is joined in order, and finishes with stop" do
      part = &%{"type" => "output_text", "text" => &1}
      message = &%{"type" => "message", "content" => Enum.map(&1, part)}
      output = [message.(["a", "b"]), %{"type" => "reasoning"}, message.(["c"])]

      assert {{:ok, %{content: "abc", finish_reason: "stop", tool_calls: [], thinking: nil}}, _} =
               complete(http(%{response("tool_round_3") | "output" => output}))
    end

    test "a truncated response finishes with length and has no content" do
      fixture = response("truncated")
      {{:ok, result}, _} = complete(http(fixture))
      assert %{content: nil, finish_reason: "length", tool_calls: []} = result
      assert result.usage == fixture["usage"]
      assert result.metadata["incomplete_details"] == %{"reason" => "max_output_tokens"}
      assert result.metadata["status"] == "incomplete"
    end

    test "another incomplete reason is the finish reason, unchanged" do
      filtered = %{
        response("truncated")
        | "incomplete_details" => %{"reason" => "content_filter"}
      }

      assert {{:ok, %{finish_reason: "content_filter"}}, _} = complete(http(filtered))
    end

    test "a refusal (constructed) is a finish reason with its text in metadata" do
      {{:ok, result}, _} = complete(http(constructed_refusal()))
      assert result.finish_reason == "refusal"
      assert result.metadata["refusal"] == "I cannot help with that."
      assert result.content == ""
    end

    test "a refusal (constructed) is not a successful broker result" do
      start_transport(List.duplicate(http(constructed_refusal()), 2))
      broker = Broker.new(@model, OpenAI)
      expected = {:error, {:incomplete_completion, "refusal"}}
      assert Broker.generate(broker, @hello) == expected
      assert Broker.generate_object(broker, @hello, %{type: "object"}) == expected
    end

    test "a failed response (constructed) is a provider error with its code" do
      {result, _} = complete(http(constructed_failure()))
      assert {:error, {:provider_error, %{"code" => "server_error"}}} = result
    end

    for {name, change} <- [
          {"an unknown status", %{"status" => "queued"}},
          {"no status", %{"status" => nil}},
          {"incomplete without a reason",
           %{"status" => "incomplete", "incomplete_details" => nil}},
          {"no output", %{"output" => nil}},
          {"arguments that are not JSON",
           %{
             "output" => [
               %{"type" => "function_call", "call_id" => "c", "name" => "n", "arguments" => "{"}
             ]
           }},
          {"a call without an ID",
           %{"output" => [%{"type" => "function_call", "name" => "n", "arguments" => "{}"}]}}
        ] do
      @change change
      test "#{name} is an invalid response" do
        assert {{:error, :invalid_response}, _} =
                 complete(http(Map.merge(response("tool_round_3"), @change)))
      end
    end

    test "a body that is not JSON is an invalid response" do
      assert {{:error, :invalid_response}, _} = complete(http("<html>"))
    end

    test "removed reasoning is reported in metadata and a warning, without a retry" do
      fixture = response("reasoning_removed")

      log =
        capture_log(fn ->
          {{:ok, result}, server} = complete(http(fixture))
          assert result.finish_reason == "tool_calls"
          assert result.metadata["input_transformations"] == fixture["input_transformations"]
          assert [_only_one] = requests(server)
        end)

      assert log =~ "did not use 1 reasoning item(s)"
    end
  end

  describe "structured output" do
    test "returns the object, and sends the schema with strict false" do
      server = start_transport([http(response("structured"))])
      schema = request("structured")["text"]["format"]["schema"]

      assert {:ok, %{"city" => "Ottawa"}} =
               Broker.generate_object(Broker.new(@model, OpenAI), @hello, schema)

      assert [%{"text" => text, "store" => false}] = bodies(server)
      assert text == request("structured")["text"]
    end

    test "uses the last message item only" do
      earlier = %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "{}"}]}
      start_transport([http(Map.update!(response("structured"), "output", &[earlier | &1]))])

      assert {:ok, %{object: %{"city" => "Ottawa"}}} =
               OpenAI.complete_object(@model, @hello, %{}, %CompletionConfig{})
    end

    test "text that is not JSON, and a response without a message, are errors" do
      text = %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "no"}]}
      outputs = [[text], []]
      start_transport(Enum.map(outputs, &http(%{response("structured") | "output" => &1})))

      for _ <- outputs do
        assert OpenAI.complete_object(@model, @hello, %{}, %CompletionConfig{}) ==
                 {:error, :invalid_json_object}
      end
    end

    test "a truncated object is an incomplete completion" do
      start_transport([http(response("truncated"))])

      assert Broker.generate_object(Broker.new(@model, OpenAI), @hello, %{}) ==
               {:error, {:incomplete_completion, "length"}}
    end
  end

  describe "native items outside the Responses API" do
    for {gateway, answer} <- [
          {OpenAIChatCompletions, %{choices: [%{message: %{content: "ok"}}]}},
          {OMLX, %{choices: [%{message: %{content: "ok"}}]}},
          {Ollama, %{message: %{content: "ok"}}}
        ] do
      @gateway gateway
      @answer answer
      test "#{inspect(gateway)} uses content and tool calls and sends none of them" do
        owner = self()
        Mox.set_mox_global()

        Mox.stub(Mojentic.HTTPMock, :post, fn _url, body, _headers, _options ->
          send(owner, {:body, IO.iodata_to_binary(body)})
          {:ok, %{status_code: 200, body: Jason.encode!(@answer)}}
        end)

        call = %ToolCall{id: "call_1", name: "lookup_balance", arguments: %{"account" => 1153}}
        items = native(response("tool_round_1")["output"])

        messages = [
          Message.user("hello"),
          %{Message.assistant("visible") | tool_calls: [call], native_items: items},
          %Message{role: :tool, content: "48211", tool_calls: [call]}
        ]

        assert {:ok, "ok"} = Broker.generate(Broker.new("m", @gateway), messages)
        assert_received {:body, body}
        refute body =~ "native_items"
        refute body =~ "encrypted-placeholder"
        assert %{"messages" => [_, assistant, _]} = Jason.decode!(body)
        assert assistant["content"] == "visible"
        assert [%{"function" => %{"name" => "lookup_balance"}}] = assistant["tool_calls"]
      end
    end
  end

  describe "a chat session" do
    defp two_turns(options, session_options \\ []) do
      server = start_transport(tool_rounds() ++ [http(response("tool_round_3"))])

      session =
        ChatSession.new(Broker.new(@model, OpenAI), [tools: [tool()]] ++ session_options)

      {:ok, answer, session} = ChatSession.send(session, prompt(), options)
      {:ok, _, session} = ChatSession.send(session, "Thanks", options)
      {answer, server |> bodies() |> List.last() |> Map.fetch!("input"), session}
    end

    test "keeps the whole turn with its native items when preserve_reasoning is true" do
      {_, [system | input], _} = two_turns(preserve_reasoning: true)
      assert system["role"] == "system"

      assert input ==
               request("tool_round_3")["input"] ++
                 response("tool_round_3")["output"] ++ input("Thanks")
    end

    test "keeps only the question and the answer by default" do
      {answer, [_system | input], session} = two_turns([])
      assistant = %{"role" => "assistant", "content" => answer}
      assert input == input(prompt()) ++ [assistant] ++ input("Thanks")
      assert Enum.all?(ChatSession.messages(session), &(&1.message.native_items == nil))
    end

    test "streaming keeps the same history in both cases" do
      for {options, expected} <- [
            {[preserve_reasoning: true],
             request("tool_round_2")["input"] ++ response("tool_round_3")["output"]},
            {[max_tokens: 10],
             input(prompt()) ++
               [
                 %{
                   "role" => "assistant",
                   "content" => content(response("tool_round_3"))
                 }
               ]}
          ] do
        server =
          start_transport([
            sse(terminal(response("tool_round_1"))),
            sse(
              event("response.output_text.delta", %{delta: content(response("tool_round_3"))}) <>
                terminal(response("tool_round_3"))
            ),
            http(response("tool_round_3"))
          ])

        session = ChatSession.new(Broker.new(@model, OpenAI), tools: [tool()])
        {:ok, stream, handle} = ChatSession.send_stream(session, prompt(), options)
        Stream.run(stream)
        session = ChatSession.finalize_stream(handle)
        {:ok, _, _} = ChatSession.send(session, "Thanks", options)

        assert [_system | input] = server |> bodies() |> List.last() |> Map.fetch!("input")
        assert input == expected ++ input("Thanks")
        stop_supervised!(Mojentic.TestSupport.ScriptedTransport)
      end
    end

    test "never starts a trimmed history with a tool result whose call was removed" do
      {_, [_system | input], _} = two_turns([preserve_reasoning: true], max_context: 70)
      calls = for %{"type" => "function_call", "call_id" => id} <- input, do: id
      outputs = for %{"type" => "function_call_output", "call_id" => id} <- input, do: id
      assert length(input) < 9
      assert outputs == calls
    end
  end

  describe "recovery and private evidence" do
    test "a retry sends an identical body, native items included" do
      busy = http(~s({"error":{"code":"server_error","message":"busy"}}), 503)
      server = start_transport([busy, http(response("tool_round_3"))])
      items = native(response("tool_round_1")["output"])
      messages = [%{Message.assistant("x") | native_items: items}]
      config = CompletionConfig.new(recovery: [max_attempts: 2, admission: fn _ -> :allow end])

      assert {:ok, %{finish_reason: "stop"}} = OpenAI.complete(@model, messages, nil, config)
      assert [first, second] = requests(server)
      assert raw_body(first) == raw_body(second)
      assert raw_body(first) =~ "encrypted-placeholder-01"
    end

    test "with recovery, a provider's rejection is a safe error with its code" do
      {{:error, error}, server} =
        complete(http(response("error_orphan_tool_output"), 400), @hello, nil, recovery: [])

      assert %CompletionError{category: :http, http_status: 400, provider: :openai} = error
      assert error.provider_code == "validation_error"
      assert path(hd(requests(server))) == "/v1/responses"
    end

    test "with recovery, truncated and failed responses are typed failures" do
      {{:error, length}, _} = complete(http(response("truncated")), @hello, nil, recovery: [])
      assert CompletionError.cause(length) == {:incomplete_completion, "length"}
      stop_supervised!(Mojentic.TestSupport.ScriptedTransport)

      {{:error, failed}, _} = complete(http(constructed_failure()), @hello, nil, recovery: [])

      assert %CompletionError{category: :provider_response, provider_code: "server_error"} =
               failed
    end

    test "cancellation after the body arrived reports what it contained" do
      body = Jason.encode!(response("tool_round_1"))
      start_transport([http(body)])
      owner = self()
      cancel = make_ref()

      hold = fn
        %{type: :response_data} ->
          send(owner, :received)
          receive do: (:never -> :ok)

        _ ->
          :ok
      end

      config = CompletionConfig.new(recovery: [cancel_ref: cancel, trace_observer: hold])
      task = Task.async(fn -> OpenAI.complete(@model, @hello, nil, config) end)
      assert_receive :received
      send(task.pid, {:cancel, cancel})

      assert {:error, %CompletionError{category: :cancellation, progress: progress}} =
               Task.await(task)

      assert progress.raw_bytes == byte_size(body)
      assert %{content: false, completed_tool_calls: 1} = progress.observed
      assert %{content: false, completed_tool_calls: 0} = progress.delivered
    end

    test "trace events name the API and contain no native items" do
      for {gateway, api, answer} <- [
            {OpenAI, "responses", response("tool_round_1")},
            {OpenAIChatCompletions, "chat_completions", %{choices: [%{message: %{content: "a"}}]}}
          ] do
        tracer = start_supervised!(TracerSystem, id: api)
        start_transport([http(answer)])
        items = native(response("tool_round_1")["output"])
        messages = [%{Message.assistant("x") | native_items: items}]
        broker = Broker.new(@model, gateway, tracer: tracer)
        assert {:ok, _} = Broker.generate_response(broker, messages)

        assert [%{metadata: %{api: ^api}}, %{metadata: %{api: ^api}}] =
                 events = TracerSystem.get_events(tracer)

        refute inspect(events, limit: :infinity, structs: false) =~ "encrypted-placeholder"
        stop_supervised!(Mojentic.TestSupport.ScriptedTransport)
      end
    end

    test "default formatting, logs and errors omit native items" do
      sentinel = "SENTINEL-ENCRYPTED"

      [reasoning, call] = response("tool_round_1")["output"]
      output = [%{reasoning | "encrypted_content" => sentinel}, call]
      first = %{response("tool_round_1") | "output" => output}
      failure = http(%{error: %{code: "invalid_encrypted_content", message: sentinel}}, 400)

      log =
        capture_log(fn ->
          start_transport([http(first), failure])
          broker = Broker.new(@model, OpenAI)
          config = CompletionConfig.new(recovery: [])
          assert {:error, error} = Broker.generate(broker, @hello, [tool()], config)
          assert error.http_status == 400
          refute inspect(error, limit: :infinity) =~ sentinel
          refute Jason.encode!(error) =~ sentinel
          stop_supervised!(Mojentic.TestSupport.ScriptedTransport)

          start_transport([http(first), failure])
          assert {:error, {:http_error, 400, _}} = Broker.generate(broker, @hello, [tool()])
        end)

      refute log =~ sentinel
      message = %{Message.assistant("x") | native_items: native(output)}
      refute inspect(message) =~ sentinel
      refute inspect(%GatewayResponse{native_items: native(output)}) =~ sentinel
      assert inspect(native(output)) == "#NativeItems<openai_responses, 2 item(s)>"
    end
  end

  defp input(text), do: [%{"role" => "user", "content" => text}]

  defp content(response),
    do: hd(for(%{"content" => [%{"text" => text}]} <- response["output"], do: text))
end
