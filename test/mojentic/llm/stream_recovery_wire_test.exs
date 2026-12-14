defmodule Mojentic.LLM.StreamRecoveryWireTest do
  use ExUnit.Case, async: false

  alias Mojentic.LLM.{Broker, ChatSession, CompletionConfig, CompletionError, Message}
  alias Mojentic.LLM.Gateways.{OpenAIChatCompletions, Ollama, OMLX}
  alias Mojentic.TestSupport.ScriptedTransport

  setup do
    client = Application.fetch_env!(:mojentic, :http_client)
    Application.put_env(:mojentic, :http_client, Mojentic.HTTP.ReqClient)
    keys = ["OPENAI_API_ENDPOINT", "OPENAI_API_KEY", "OLLAMA_HOST", "OMLX_HOST", "OMLX_API_KEY"]
    old = Map.new(keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Application.put_env(:mojentic, :http_client, client)

      Enum.each(old, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    :ok
  end

  @tag :omlx_keepalive_contract
  @tag :omlx_keepalive_proof
  test "oMLX recovery ignores coalesced keepalives around real provider completion" do
    owner = self()

    keepalive =
      sse(%{
        model: "keepalive",
        choices: [
          %{
            delta: %{content: "ghost", reasoning_content: "ghost", tool_calls: [%{index: 0}]},
            finish_reason: "length"
          }
        ],
        usage: %{total_tokens: 999}
      })

    content =
      sse(%{model: "real-model", choices: [%{delta: %{content: "answer"}, finish_reason: nil}]})

    stop =
      sse(%{
        model: "real-model",
        choices: [%{delta: %{}, finish_reason: "stop"}],
        usage: %{total_tokens: 7}
      })

    wire = keepalive <> content <> keepalive <> stop <> keepalive <> "data: [DONE]\n\n"
    server = server(OMLX, [http(200, wire)])

    assert [{:content, "answer"}, {:completed, evidence}] =
             invoke(OMLX, :events, config(observer: &send(owner, {:event, &1}))) |> Enum.to_list()

    assert evidence == %{
             finish_reason: "stop",
             provider_model: "real-model",
             usage: %{"total_tokens" => 7},
             metadata: evidence.metadata
           }

    lifecycle = collect_events()
    assert Enum.map(lifecycle, & &1.type) == [:attempt_started, :attempt_succeeded]
    assert_ids(lifecycle, 1)
    [request] = GenServer.call(server, :requests)
    assert body(request)["messages"] == [%{"role" => "user", "content" => "sentinel-input"}]
    assert body(request)["stream_options"] == %{"include_usage" => true}
    assert_receive {:transport_request, ^request}
    refute_received {:transport_request, _}
  end

  for mode <- [:events, :legacy] do
    @mode mode
    @tag :telemetry_proof
    test "Ollama #{@mode} length terminal preserves telemetry and rejects semantic output" do
      owner = self()

      frame = %{
        model: "fixture-model",
        done: true,
        done_reason: "length",
        message: %{content: "é🙂", thinking: "思"},
        prompt_eval_count: 7,
        eval_count: 3,
        total_duration: 900,
        load_duration: 100,
        prompt_eval_duration: 200,
        eval_duration: 600
      }

      server = server(Ollama, [http(200, Jason.encode!(frame) <> "\n")])

      events =
        invoke(Ollama, @mode, config(observer: &send(owner, {:event, &1}))) |> Enum.to_list()

      assert [{:progress, progress}, {:metrics, metrics}, {:error, %CompletionError{} = error}] =
               events

      assert progress.frame_index == 1
      assert progress.content_bytes == 6
      assert progress.reasoning_bytes == 3
      assert progress.done == true
      assert metrics.prompt_eval_count == 7
      assert metrics.eval_count == 3
      assert metrics.total_duration == 900
      assert metrics.load_duration == 100
      assert metrics.prompt_eval_duration == 200
      assert metrics.eval_duration == 600
      [start | _] = collect_events()

      assert Map.take(progress, [:logical_request_id, :attempt_id, :wire_attempt]) ==
               trace_ids(start.metadata)

      assert Map.take(metrics, [:logical_request_id, :attempt_id, :wire_attempt]) ==
               trace_ids(start.metadata)

      assert CompletionError.cause(error) ==
               {:incomplete_completion,
                %{
                  finish_reason: "length",
                  usage: %{"prompt_eval_count" => 7, "eval_count" => 3},
                  provider_model: "fixture-model",
                  metadata: %{
                    "total_duration" => 900,
                    "load_duration" => 100,
                    "prompt_eval_duration" => 200,
                    "eval_duration" => 600
                  }
                }}

      refute error.retry_eligible
      assert error.progress.delivered.content == false
      assert GenServer.call(server, :requests) |> length() == 1
    end
  end

  for mode <- [:events, :legacy] do
    @mode mode
    @tag :telemetry_contract
    test "Ollama #{@mode} successful frames preserve exact ordered telemetry" do
      first = %{message: %{content: "é", thinking: "思"}, done: false, eval_count: 2}
      final = telemetry_terminal("stop")
      server = server(Ollama, [http(200, ndjson(first) <> ndjson(final))])
      events = invoke(Ollama, @mode, config()) |> Enum.to_list()
      assert [{:progress, p1}, {:metrics, m1} | rest] = events
      assert p1.content_bytes == 2
      assert p1.reasoning_bytes == 3
      assert p1.frame_index == 1
      assert m1.eval_count == 2
      refute Map.has_key?(m1, :prompt_eval_count)
      semantics = if @mode == :legacy, do: [thinking: "思", content: "é"], else: [content: "é"]
      assert Enum.take(rest, length(semantics)) == semantics
      rest = Enum.drop(rest, length(semantics))
      assert [{:progress, p2}, {:metrics, m2}, {:content, "🙂"} | terminal] = rest
      assert p2.content_bytes == 4
      assert p2.reasoning_bytes == 0
      assert p2.frame_index == 2
      assert p2.done
      assert m2.eval_count == 3
      assert m2.total_duration == 900

      assert Map.take(p1, [:logical_request_id, :attempt_id, :wire_attempt]) ==
               Map.take(p2, [:logical_request_id, :attempt_id, :wire_attempt])

      assert [{:completed, _}] = terminal
      assert length(GenServer.call(server, :requests)) == 1
    end

    for invalid <- [
          :count,
          :duration,
          :content,
          :thinking,
          :message,
          :done,
          :model,
          :reason,
          :tools
        ] do
      @invalid invalid
      @tag :telemetry_contract
      test "Ollama #{@mode} malformed #{@invalid} frame cannot invent telemetry" do
        frame = telemetry_terminal("length")

        frame =
          case @invalid do
            :count -> Map.put(frame, :eval_count, "3")
            :duration -> Map.put(frame, :total_duration, -1)
            :content -> put_in(frame, [:message, :content], 7)
            :thinking -> put_in(frame, [:message, :thinking], [])
            :message -> Map.put(frame, :message, [])
            :done -> Map.put(frame, :done, "true")
            :model -> Map.put(frame, :model, [])
            :reason -> Map.put(frame, :done_reason, [])
            :tools -> put_in(frame, [:message, :tool_calls], 7)
          end

        server = server(Ollama, [http(200, ndjson(frame))])
        assert [{:error, error}] = invoke(Ollama, @mode, config()) |> Enum.to_list()
        assert error.category == :protocol
        assert length(GenServer.call(server, :requests)) == 1
      end
    end

    @tag :telemetry_contract
    test "Ollama #{@mode} admitted retry resets frame index and changes attempt identity" do
      first = ndjson(%{message: %{}, done: false, eval_count: 0})
      server = server(Ollama, [truncated(first), http(200, ndjson(telemetry_terminal("stop")))])
      events = invoke(Ollama, @mode, config()) |> Enum.to_list()

      assert [
               {:progress, p1},
               {:metrics, m1},
               {:progress, p2},
               {:metrics, m2},
               {:content, "🙂"} | _
             ] = events

      assert p1.frame_index == 1
      assert p2.frame_index == 1
      assert p1.wire_attempt == 1
      assert p2.wire_attempt == 2
      assert p1.logical_request_id == p2.logical_request_id
      refute p1.attempt_id == p2.attempt_id
      assert m1.attempt_id == p1.attempt_id
      assert m2.attempt_id == p2.attempt_id
      assert [request, request] = GenServer.call(server, :requests)
    end

    @tag :telemetry_contract
    test "Ollama #{@mode} paused consumer cancellation discards buffered metrics and output" do
      frame =
        telemetry_terminal("length")
        |> put_in([:message, :tool_calls], [
          %{function: %{name: "count", arguments: %{value: "once"}}}
        ])

      body = ndjson(frame)
      server = server(Ollama, [{:stream_hold, http(200, body)}])
      cancel = make_ref()
      stream = invoke(Ollama, @mode, config(cancel_ref: cancel))

      assert {:suspended, {:progress, progress}, continuation} =
               Enumerable.reduce(stream, {:cont, nil}, fn event, _ -> {:suspend, event} end)

      assert progress.content_bytes == 4
      assert progress.tool_fragments == 1
      send(self(), {:cancel, cancel})
      assert {:suspended, {:error, error}, rest} = continuation.({:cont, nil})
      assert error.category == :cancellation
      assert error.progress.observed.content
      assert error.progress.observed.tool_fragments == 1
      assert error.progress.observed.completed_tool_calls == 0
      refute error.progress.delivered.content
      assert error.progress.delivered.completed_tool_calls == 0
      assert {done, _} = rest.({:cont, nil})
      assert done in [:done, :halted]
      assert GenServer.call(server, :closed_responses) == [:closed]
      assert length(GenServer.call(server, :requests)) == 1
    end

    @tag :telemetry_contract
    test "Ollama #{@mode} capture failure retains exact rejected terminal evidence" do
      frame =
        telemetry_terminal("length")
        |> put_in([:message, :tool_calls], [
          %{function: %{name: "count", arguments: %{value: "once"}}}
        ])

      body = ndjson(frame)
      server = server(Ollama, [http(200, body)])

      config =
        config(
          trace_observer: fn event ->
            if event.type == :response_data, do: raise("capture failed")
            :ok
          end
        )

      assert [{:error, error}] = invoke(Ollama, @mode, config) |> Enum.to_list()
      assert error.reason == :capture_failed
      assert error.progress.observed.content
      assert error.progress.observed.completed_tool_calls == 0
      refute error.progress.delivered.content
      assert CompletionError.received_evidence(error).body == body
      assert length(GenServer.call(server, :requests)) == 1
    end

    @tag :telemetry_contract
    test "Ollama #{@mode} provider errors preserve original cause without telemetry" do
      server = server(Ollama, [http(200, ndjson(%{error: "provider fixture"}))])
      assert [{:error, error}] = invoke(Ollama, @mode, config()) |> Enum.to_list()
      assert error.category == :provider_response
      assert CompletionError.cause(error) == {:provider_error, "provider fixture"}
      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  for caller <- [:broker_events, :broker_legacy, :session], reason <- ["stop", "length"] do
    @caller caller
    @reason reason
    @tag :telemetry_contract
    test "Ollama #{@caller} #{@reason} forwards metadata without accumulating it" do
      server = server(Ollama, [http(200, ndjson(telemetry_terminal(@reason)))])
      broker = Broker.new("fixture-model", Ollama)
      config = config()

      {stream, handle} =
        case @caller do
          :broker_events ->
            {Broker.generate_stream_events(broker, [Message.user("input")], config), nil}

          :broker_legacy ->
            {Broker.generate_stream(broker, [Message.user("input")], nil, config), nil}

          :session ->
            {:ok, stream, handle} =
              ChatSession.send_stream(ChatSession.new(broker), "input", recovery: config.recovery)

            {stream, handle}
        end

      assert [{:progress, p}, {:metrics, m} | rest] = Enum.to_list(stream)
      assert p.content_bytes == 4
      assert m.total_duration == 900

      if @reason == "length" do
        assert [{:error, %CompletionError{}}] = rest
        if handle, do: assert({:error, %CompletionError{}} = ChatSession.finalize_stream(handle))
      else
        case @caller do
          :broker_events ->
            assert [{:content, "🙂"}, {:completed, _}] = rest

          :broker_legacy ->
            assert ["🙂", {:completed, _}] = rest

          :session ->
            assert ["🙂", {:completed, _}] = rest
            session = ChatSession.finalize_stream(handle)
            assert List.last(ChatSession.messages(session)).message.content == "🙂"
        end
      end

      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  for caller <- [:broker, :session] do
    @caller caller
    @tag :telemetry_contract
    test "Ollama #{@caller} completed tool executes once before rejected follow-up" do
      server =
        server(Ollama, [tool_response(Ollama), http(200, ndjson(telemetry_terminal("length")))])

      tool = %Mojentic.TestSupport.CountingTool{owner: self()}
      broker = Broker.new("fixture-model", Ollama)

      stream =
        case @caller do
          :broker ->
            Broker.generate_stream(broker, [Message.user("input")], [tool], config())

          :session ->
            {:ok, stream, _handle} =
              ChatSession.send_stream(ChatSession.new(broker, tools: [tool]), "input",
                recovery: config().recovery
              )

            stream
        end

      assert [
               {:progress, first},
               {:completed, _},
               {:progress, second},
               {:metrics, _},
               {:error, error}
             ] =
               Enum.to_list(stream)

      refute first.logical_request_id == second.logical_request_id
      assert error.progress.delivered.completed_tool_calls == 0
      assert_receive {:tool_executed, %{"value" => "sentinel-tool"}}
      refute_received {:tool_executed, _}
      assert length(GenServer.call(server, :requests)) == 2
    end
  end

  for mode <- [:events, :legacy] do
    @mode mode
    @tag :telemetry_contract
    test "Ollama #{@mode} rejected terminal retains preceding accepted semantics" do
      body =
        ndjson(%{message: %{content: "é"}, done: false}) <> ndjson(telemetry_terminal("length"))

      server = server(Ollama, [http(200, body)])

      assert [
               {:progress, first},
               {:content, "é"},
               {:progress, last},
               {:metrics, _},
               {:error, error}
             ] = invoke(Ollama, @mode, config()) |> Enum.to_list()

      assert first.frame_index == 1
      assert last.frame_index == 2
      assert error.progress.delivered.content
      assert error.progress.raw_bytes == byte_size(body)
      assert length(GenServer.call(server, :requests)) == 1
    end

    @tag :telemetry_contract
    test "Ollama #{@mode} recovery disabled reports length terminal evidence without telemetry" do
      server = server(Ollama, [http(200, ndjson(telemetry_terminal("length")))])
      events = invoke(Ollama, @mode, CompletionConfig.new()) |> Enum.to_list()

      if @mode == :legacy do
        assert [{:completed, evidence}] = events
        assert evidence.finish_reason == "length"
      else
        assert [{:content, "🙂"}, {:error, {:incomplete_completion, evidence}}] = events
        assert evidence.finish_reason == "length"
      end

      assert [_request] = GenServer.call(server, :requests)
    end
  end

  for gateway <- [OpenAIChatCompletions, OMLX], mode <- [:events, :legacy] do
    @gateway gateway
    @mode mode
    @tag :telemetry_contract
    test "#{gateway} #{@mode} cannot fabricate Ollama telemetry" do
      server = server(@gateway, [success(@gateway)])
      events = invoke(@gateway, @mode, config()) |> Enum.to_list()

      assert [{:content, "answer"}, {:completed, _}] = events

      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  for mode <- [:events, :legacy] do
    @mode mode
    @tag :telemetry_contract
    test "Ollama #{@mode} rejected terminal cannot complete its tool" do
      frame =
        telemetry_terminal("length")
        |> put_in([:message, :tool_calls], [
          %{function: %{name: "count", arguments: %{value: "once"}}}
        ])

      server = server(Ollama, [http(200, ndjson(frame))])

      assert [{:progress, p}, {:metrics, _}, {:error, error}] =
               invoke(Ollama, @mode, config()) |> Enum.to_list()

      assert p.tool_fragments == 1
      assert error.progress.observed.tool_fragments == 1
      assert error.progress.observed.completed_tool_calls == 0
      assert error.progress.delivered.completed_tool_calls == 0
      refute error.retry_eligible
      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  for mode <- [:events, :legacy], reason <- ["stop", "length"], invalid <- [:name, :arguments] do
    @mode mode
    @reason reason
    @invalid invalid
    @tag :telemetry_contract
    test "Ollama #{@mode} #{@reason} malformed terminal tool #{@invalid} has no telemetry" do
      function =
        if @invalid == :name, do: %{arguments: %{}}, else: %{name: "count", arguments: "["}

      frame =
        telemetry_terminal(@reason) |> put_in([:message, :tool_calls], [%{function: function}])

      server = server(Ollama, [http(200, ndjson(frame))])
      assert [{:error, error}] = invoke(Ollama, @mode, config()) |> Enum.to_list()
      assert CompletionError.cause(error) == :invalid_stream_event
      assert error.progress.observed.completed_tool_calls == 0
      assert error.progress.delivered.completed_tool_calls == 0
      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  @tag :telemetry_contract
  test "Ollama legacy validates complete fragmented tools before successful telemetry" do
    server =
      server(Ollama, [
        http(200, fragmented_tools(Ollama, :start) <> fragmented_tools(Ollama, :finish))
      ])

    assert [{:progress, start}, {:progress, finish}, {:tool_calls, calls}, {:completed, _}] =
             invoke(Ollama, :legacy, config()) |> Enum.to_list()

    assert start.frame_index == 1
    assert finish.frame_index == 2
    assert finish.done

    assert Enum.map(calls, & &1.arguments) == [
             %{"value" => "sentinel-tool-0"},
             %{"value" => "sentinel-tool-1"}
           ]

    assert length(GenServer.call(server, :requests)) == 1
  end

  defp telemetry_terminal(reason),
    do: %{
      model: "fixture-model",
      done: true,
      done_reason: reason,
      message: %{content: "🙂"},
      eval_count: 3,
      total_duration: 900
    }

  defp ndjson(frame), do: Jason.encode!(frame) <> "\n"

  @tag :exact_trace_proof
  test "exact trace retains streaming HTTP failure bytes and capture failure prevents resend" do
    owner = self()
    body = "response-sentinel-secret"
    server = start_supervised!({ScriptedTransport, {self(), [http(503, body)]}})
    assert_receive {:transport_id, port}
    System.put_env("OPENAI_API_ENDPOINT", "http://127.0.0.1:#{port}/v1")
    System.put_env("OPENAI_API_KEY", "credential-sentinel-secret")

    config =
      CompletionConfig.new(
        recovery: [
          max_attempts: 3,
          trace_observer: fn event ->
            send(owner, {:trace, event})
            if event.type == :response_data, do: raise("capture-sentinel-secret")
            :ok
          end,
          observer: &send(owner, {:lifecycle, &1})
        ]
      )

    assert [{:error, %CompletionError{} = error}] =
             OpenAIChatCompletions.complete_stream_events(
               "gpt-4o",
               [Message.user("input-sentinel-secret")],
               config
             )
             |> Enum.to_list()
             |> semantic_events()

    assert error.reason == :capture_failed
    assert error.wire_attempt == 1
    assert_receive {:trace, %{type: :request, body: request_body, ids: ids}}
    assert_receive {:trace, %{type: :response_headers, status: 503, ids: ^ids}}
    assert_receive {:trace, %{type: :response_data, body: ^body, ids: ^ids}}
    assert ids.logical_request_id == error.logical_request_id
    assert ids.attempt_id == error.attempt_id
    assert ids.wire_attempt == error.wire_attempt
    [request] = GenServer.call(server, :requests)
    [_, encoded] = String.split(request, "\r\n\r\n", parts: 2)
    assert request_body == encoded
    refute inspect(error) =~ "sentinel-secret"
    refute Jason.encode!(error) =~ "sentinel-secret"
    refute_received {:trace, %{type: :response_end}}
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX],
      mode <- [:events, :legacy],
      outcome <- [:retry_success, :exhaustion, :partial, :malformed, :terminal_capture_failure] do
    @gateway gateway
    @mode mode
    @outcome outcome
    test "#{gateway} #{mode} exact streaming trace #{outcome} retains observed chunks" do
      owner = self()
      failure = "response-sentinel-secret"

      responses =
        case @outcome do
          :retry_success -> [http(503, failure), success(@gateway)]
          :exhaustion -> [http(503, failure), http(503, failure)]
          :partial -> [truncated(partial(@gateway, :content))]
          :malformed -> [http(200, malformed(@gateway, %{tool_calls: 7}))]
          :terminal_capture_failure -> [success(@gateway)]
        end

      server = server(@gateway, responses)

      config =
        config(
          trace_observer: fn event ->
            send(owner, {:exact_trace, event})

            if @outcome == :terminal_capture_failure and event.type == :response_end,
              do: raise("capture-sentinel-secret")

            :ok
          end,
          observer: &send(owner, {:exact_lifecycle, &1})
        )

      result = semantic_invoke(@gateway, @mode, config) |> Enum.to_list() |> semantic_events()

      if @outcome == :retry_success do
        refute Enum.any?(result, &match?({:error, _}, &1))
      else
        assert {:error, error} = List.last(result)

        if @outcome == :terminal_capture_failure do
          assert error.reason == :capture_failed
          assert error.progress.observed.content
          assert error.progress.delivered.content
          assert error.progress.raw_bytes > 0
        end

        refute inspect(error) =~ "sentinel"
        refute Jason.encode!(error) =~ "sentinel"
      end

      traces = exact_messages(:exact_trace)
      lifecycle = exact_messages(:exact_lifecycle)
      requests = GenServer.call(server, :requests)
      assert length(requests) == length(responses)
      grouped = Enum.group_by(traces, & &1.ids.wire_attempt)

      for {response, number} <- Enum.with_index(responses, 1) do
        [_, expected_body] = String.split(response, "\r\n\r\n", parts: 2)
        events = grouped[number]
        [request_event] = Enum.filter(events, &(&1.type == :request))
        [_, encoded] = String.split(Enum.at(requests, number - 1), "\r\n\r\n", parts: 2)
        assert request_event.body == encoded

        assert Enum.filter(events, &(&1.type == :response_data))
               |> Enum.map(& &1.body)
               |> IO.iodata_to_binary() == expected_body

        assert Enum.all?(events, &(&1.ids == request_event.ids))
        assert Enum.count(events, &(&1.type == :response_end)) == 1
        assert Enum.map(Enum.take(events, 2), & &1.type) == [:request, :response_headers]
        assert Enum.all?(Enum.slice(events, 2, length(events) - 3), &(&1.type == :response_data))
        assert List.last(events).type == :response_end

        expected =
          if String.starts_with?(response, "HTTP/1.1 503") or @outcome == :partial,
            do: :failed,
            else: :consumer_halted

        assert List.last(events).outcome == expected

        [started] =
          Enum.filter(
            lifecycle,
            &(&1.type == :attempt_started and &1.metadata.wire_attempt == number)
          )

        assert Map.take(started.metadata, [:logical_request_id, :attempt_id, :wire_attempt]) ==
                 request_event.ids

        [headers] = Enum.filter(events, &(&1.type == :response_headers))
        [_, expected_status] = Regex.run(~r/^HTTP\/1\.1 (\d+)/, response)
        assert headers.status == String.to_integer(expected_status)
        assert {"x-request-id", "fixture-73"} in headers.headers
        assert_wire_request(request_event, Enum.at(requests, number - 1), started.metadata)
      end

      refute inspect(lifecycle) =~ "sentinel"
      ids = Enum.filter(traces, &(&1.type == :request)) |> Enum.map(& &1.ids)
      assert Enum.uniq(Enum.map(ids, & &1.logical_request_id)) |> length() == 1
      assert Enum.uniq(Enum.map(ids, & &1.attempt_id)) |> length() == length(responses)

      case List.last(result) do
        {:error, error} ->
          assert Enum.map(
                   error.history,
                   &Map.take(&1, [:logical_request_id, :attempt_id, :wire_attempt])
                 ) == ids

        _ ->
          :ok
      end

      if length(requests) == 2, do: assert(Enum.at(requests, 0) == Enum.at(requests, 1))
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX],
      mode <- [:events, :legacy],
      stage <- [:before_dispatch, :during_capture] do
    @gateway gateway
    @mode mode
    @stage stage
    test "#{gateway} #{mode} exact trace cancellation #{stage} is authoritative" do
      owner = self()
      server = server(@gateway, [success(@gateway)])
      cancel = make_ref()

      config =
        config(
          cancel_ref: cancel,
          trace_observer: fn event ->
            send(owner, {:cancel_trace, event})

            if @stage == :during_capture and event.type == :response_data do
              send(owner, {:capturing, self()})

              receive do
                :release_capture -> :ok
              end
            end

            :ok
          end
        )

      supervisor = start_supervised!(Task.Supervisor)

      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          if @stage == :before_dispatch, do: send(self(), {:cancel, cancel})
          semantic_invoke(@gateway, @mode, config) |> Enum.to_list() |> semantic_events()
        end)

      if @stage == :during_capture do
        assert_receive {:capturing, worker}, 2000
        monitor = Process.monitor(worker)
        send(task.pid, {:cancel, cancel})
        assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 2000
      end

      assert [{:error, error}] = semantic_events(Task.await(task, 2000))
      assert error.category == :cancellation
      count = if @stage == :before_dispatch, do: 0, else: 1
      assert error.wire_attempt == count
      assert length(GenServer.call(server, :requests)) == count
      if count == 0, do: refute_received({:cancel_trace, _})
      refute inspect(error) =~ "sentinel"
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX], entrypoint <- [:broker, :session] do
    @gateway gateway
    @entrypoint entrypoint
    test "#{gateway} #{@entrypoint} forwards exact trace and prevents tools on capture failure" do
      owner = self()
      server = server(@gateway, [tool_response(@gateway)])

      config =
        config(
          trace_observer: fn event ->
            send(owner, {:forwarded_trace, event})
            if event.type == :response_end, do: raise("capture-sentinel")
            :ok
          end
        )

      tool = %Mojentic.TestSupport.CountingTool{owner: owner}
      broker = Broker.new("gpt-4o", @gateway)

      stream =
        case @entrypoint do
          :broker ->
            Broker.generate_stream(broker, [Message.user("sentinel-input")], [tool], config)

          :session ->
            session = ChatSession.new(broker, tools: [tool])

            {:ok, stream, handle} =
              ChatSession.send_stream(session, "sentinel-input", recovery: config.recovery)

            send(owner, {:session_handle, handle})
            stream
        end

      assert [{:error, error}] = semantic_events(Enum.to_list(stream))
      assert error.reason == :capture_failed
      assert_receive {:forwarded_trace, %{type: :request, body: encoded}}
      [request] = GenServer.call(server, :requests)
      [_, actual] = String.split(request, "\r\n\r\n", parts: 2)
      assert encoded == actual
      refute_received {:tool_executed, _}

      if @entrypoint == :session do
        assert_receive {:session_handle, handle}
        assert ChatSession.finalize_stream(handle) == {:error, error}
      end

      refute inspect(error) =~ "sentinel"
    end
  end

  defp exact_messages(tag, acc \\ []) do
    receive do
      {^tag, event} -> exact_messages(tag, [event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "delivered content interrupts through real Req without replay or successful terminal" do
    frame =
      "data: " <> Jason.encode!(%{choices: [%{delta: %{content: "sentinel-output"}}]}) <> "\n\n"

    response =
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: #{byte_size(frame) + 100}\r\nConnection: close\r\n\r\n#{frame}"

    server = start_supervised!({ScriptedTransport, {self(), [response]}})
    assert_receive {:transport_id, port}
    System.put_env("OPENAI_API_ENDPOINT", "http://127.0.0.1:#{port}/v1")
    System.put_env("OPENAI_API_KEY", "sentinel-credential")
    config = CompletionConfig.new(recovery: [max_attempts: 3, base_delay: 0])

    assert [{:content, "sentinel-output"}, {:error, %CompletionError{} = error}] =
             OpenAIChatCompletions.complete_stream_events(
               "gpt-4o",
               [Message.user("sentinel-input")],
               config
             )
             |> Enum.to_list()
             |> semantic_events()

    assert error.reason == :stream_interrupted
    assert error.progress.observed.content
    assert error.progress.delivered.content
    assert error.progress.raw_bytes == byte_size(frame)
    assert error.wire_attempt == 1
    assert length(error.history) == 1
    refute inspect(error) =~ "sentinel"
    [request] = GenServer.call(server, :requests)
    [_, body] = String.split(request, "\r\n\r\n", parts: 2)
    assert Jason.decode!(body)["messages"] == [%{"role" => "user", "content" => "sentinel-input"}]
  end

  @tag :boundary_correction
  @tag :boundary_proof
  test "OpenAI broker failing tool protects default observability without replay" do
    assert_private_tool_failure(OpenAIChatCompletions)
  end

  @tag :boundary_correction
  @tag :boundary_proof
  test "OpenAI legacy parser exception retains same-chunk semantic observations and bytes" do
    content = partial(OpenAIChatCompletions, :content)
    reasoning = partial(OpenAIChatCompletions, :reasoning)
    tools = partial(OpenAIChatCompletions, :tools)
    malformed = sse(%{choices: [%{delta: %{tool_calls: [%{function: %{arguments: 7}}]}}]})
    chunk = content <> reasoning <> tools <> malformed
    server = server(OpenAIChatCompletions, [http(200, chunk)])
    owner = self()

    assert [{:error, error}] =
             invoke(OpenAIChatCompletions, :legacy, config(observer: &send(owner, {:event, &1})))
             |> Enum.to_list()
             |> semantic_events()

    assert error.progress.raw_bytes == byte_size(chunk)

    assert error.progress.observed == %{
             content: true,
             reasoning: true,
             tool_fragments: 2,
             completed_tool_calls: 0
           }

    assert error.progress.delivered == semantic_progress(:content, false, 0)
    assert error.reason == :stream_interrupted
    assert error.wire_attempt == 1
    assert [history] = error.history
    assert history.progress == error.progress
    assert length(GenServer.call(server, :requests)) == 1
    lifecycle = collect_events()
    assert Enum.map(lifecycle, & &1.type) == [:attempt_started, :attempt_failed, :exhausted]
    assert_ids(lifecycle, 1)
    refute inspect(error) =~ "sentinel"
  end

  for gateway <- [Ollama, OMLX] do
    @gateway gateway
    @tag :boundary_correction
    test "#{gateway} broker failing tool protects default observability without replay" do
      assert_private_tool_failure(@gateway)
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX], entrypoint <- [:adapter, :broker] do
    @gateway gateway
    @entrypoint entrypoint
    @tag :completed_observation_proof
    test "#{gateway} #{entrypoint} retains fragmented completed tools before observation failure" do
      owner = self()
      first = partial(@gateway, :content) <> fragmented_tools(@gateway, :start)
      chunk = fragmented_tools(@gateway, :finish) <> malformed(@gateway, %{tool_calls: 7})

      response =
        String.replace(
          http(200, first),
          "Content-Length: #{byte_size(first)}",
          "Content-Length: #{byte_size(first <> chunk)}"
        )

      server = server(@gateway, [{:stream_hold, response}])
      supervisor = start_supervised!(Task.Supervisor)
      tool = %Mojentic.TestSupport.CountingTool{owner: owner}
      config = config(observer: &send(owner, {:event, &1}))

      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          stream =
            if @entrypoint == :adapter do
              @gateway.complete_stream("gpt-4o", [Message.user("sentinel-input")], [tool], config)
            else
              Broker.generate_stream(
                Broker.new("gpt-4o", @gateway),
                [Message.user("sentinel-input")],
                [tool],
                config
              )
            end

          stream
          |> Stream.each(&send(owner, {:delivered, &1}))
          |> Enum.to_list()
          |> semantic_events()
        end)

      delivered =
        if @entrypoint == :adapter, do: {:content, "sentinel-output"}, else: "sentinel-output"

      assert_receive {:delivered, ^delivered}, 2000
      assert :ok = GenServer.call(server, {:release, chunk})
      assert [^delivered, {:error, error}] = semantic_events(Task.await(task, 2000))

      assert_parser_progress(
        error,
        byte_size(first <> chunk),
        %{content: true, reasoning: false, tool_fragments: 4, completed_tool_calls: 2},
        semantic_progress(:content, true, 0),
        server
      )

      assert_failure_lifecycle(error, collect_events())
      refute_received {:tool_executed, _}
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX], mode <- [:legacy, :events] do
    @gateway gateway
    @mode mode
    @tag :boundary_correction
    test "#{gateway} #{mode} observation exception retains valid same-chunk semantics" do
      chunk =
        partial(@gateway, :content) <>
          partial(@gateway, :reasoning) <>
          partial(@gateway, :tools) <> malformed(@gateway, %{tool_calls: 7})

      server = server(@gateway, [http(200, chunk)])
      owner = self()

      events =
        semantic_invoke(@gateway, @mode, config(observer: &send(owner, {:event, &1})))
        |> Enum.to_list()
        |> semantic_events()

      assert [{:error, error}] = events

      assert_parser_progress(
        error,
        byte_size(chunk),
        %{content: true, reasoning: true, tool_fragments: 1, completed_tool_calls: 0},
        semantic_progress(:content, false, 0),
        server
      )

      assert_failure_lifecycle(error, collect_events())
    end

    @tag :boundary_correction
    test "#{gateway} #{mode} parser exception preserves previously delivered output" do
      first = partial(@gateway, :content)
      chunk = partial(@gateway, :reasoning) <> malformed(@gateway, %{tool_calls: 7})

      response =
        String.replace(
          http(200, first),
          "Content-Length: #{byte_size(first)}",
          "Content-Length: #{byte_size(first <> chunk)}"
        )

      server = server(@gateway, [{:stream_hold, response}])
      owner = self()
      supervisor = start_supervised!(Task.Supervisor)

      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          semantic_invoke(@gateway, @mode, config(observer: &send(owner, {:event, &1})))
          |> Stream.each(&send(owner, {:delivered, &1}))
          |> Enum.to_list()
          |> semantic_events()
        end)

      assert_receive {:delivered, {:content, "sentinel-output"}}, 2000
      assert :ok = GenServer.call(server, {:release, chunk})

      assert [{:content, "sentinel-output"}, {:error, error}] =
               semantic_events(Task.await(task, 2000))

      assert_parser_progress(
        error,
        byte_size(first <> chunk),
        %{content: true, reasoning: true, tool_fragments: 0, completed_tool_calls: 0},
        semantic_progress(:content, true, 0),
        server
      )

      assert_failure_lifecycle(error, collect_events())
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX] do
    @gateway gateway
    @tag :boundary_correction
    test "#{gateway} legacy parsing exception preserves completed but undelivered tools" do
      [_, completed] = String.split(tool_response(@gateway), "\r\n\r\n", parts: 2)

      chunk =
        partial(@gateway, :content) <>
          partial(@gateway, :reasoning) <>
          completed <>
          malformed(@gateway, %{tool_calls: [%{function: %{arguments: 7}}]})

      server = server(@gateway, [http(200, chunk)])
      owner = self()
      tool = %Mojentic.TestSupport.CountingTool{owner: owner}

      assert [{:error, error}] =
               Broker.generate_stream(
                 Broker.new("gpt-4o", @gateway),
                 [Message.user("sentinel-input")],
                 [tool],
                 config(observer: &send(owner, {:event, &1}))
               )
               |> Enum.to_list()
               |> semantic_events()

      assert_parser_progress(
        error,
        byte_size(chunk),
        %{content: true, reasoning: true, tool_fragments: 2, completed_tool_calls: 1},
        semantic_progress(:content, false, 0),
        server
      )

      assert_failure_lifecycle(error, collect_events())
      refute_received {:tool_executed, _}
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX], mode <- [:legacy, :events] do
    @gateway gateway
    @mode mode
    test "#{gateway} #{mode} recovers 503 with immutable full payload and exact lifecycle" do
      owner = self()

      server =
        server(@gateway, [http(503, "sentinel-error", "Retry-After: 1\r\n"), success(@gateway)])

      config =
        config(
          observer: &send(owner, {:event, &1}),
          sleeper: fn delay ->
            send(owner, {:delay, delay})
            :ok
          end
        )

      events = semantic_invoke(@gateway, @mode, config) |> Enum.to_list() |> semantic_events()
      assert hd(events) == {:content, "answer"}
      if @mode == :events, do: assert(match?({:completed, _}, List.last(events)))
      assert_receive {:delay, 1000}
      [first, second] = GenServer.call(server, :requests)
      assert first == second
      assert body(first)["messages"] == [%{"role" => "user", "content" => "sentinel-input"}]
      lifecycle = collect_events()

      assert Enum.map(lifecycle, & &1.type) == [
               :attempt_started,
               :attempt_failed,
               :admission_pending,
               :admission_allowed,
               :backoff_started,
               :retry_started,
               :attempt_started,
               :attempt_succeeded
             ]

      assert_ids(lifecycle, 2)
      failed = Enum.at(lifecycle, 1).metadata
      assert failed.http_status == 503
      assert failed.retry_after == %{kind: :delay_seconds, value: 1}
      assert failed.provider_request_id == "fixture-73"
      assert failed.progress.headers_received
      refute inspect(lifecycle) =~ "sentinel"
    end

    test "#{gateway} #{mode} persistent failures preserve exact bounded identities and histories" do
      owner = self()
      server = server(@gateway, List.duplicate(http(504, "sentinel-error"), 3))

      assert [{:error, error}] =
               invoke(
                 @gateway,
                 @mode,
                 config(max_attempts: 3, observer: &send(owner, {:event, &1}))
               )
               |> Enum.to_list()
               |> semantic_events()

      assert error.wire_attempt == 3
      assert Enum.map(error.history, & &1.http_status) == [504, 504, 504]
      [first, second, third] = GenServer.call(server, :requests)
      assert first == second and second == third
      lifecycle = collect_events()

      assert Enum.map(lifecycle, & &1.type) == [
               :attempt_started,
               :attempt_failed,
               :admission_pending,
               :admission_allowed,
               :backoff_started,
               :retry_started,
               :attempt_started,
               :attempt_failed,
               :admission_pending,
               :admission_allowed,
               :backoff_started,
               :retry_started,
               :attempt_started,
               :attempt_failed,
               :exhausted
             ]

      assert_ids(lifecycle, 3)
      started = Enum.filter(lifecycle, &(&1.type == :attempt_started))

      assert Enum.map(started, & &1.metadata.attempt_id) ==
               Enum.map(error.history, & &1.attempt_id)

      assert Enum.all?(error.history, &(&1.logical_request_id == error.logical_request_id))
      refute Jason.encode!(error) =~ "sentinel"
    end

    for semantic <- [:content, :reasoning, :tools] do
      @semantic semantic
      test "#{gateway} #{mode} partial #{semantic} cannot replay or execute incomplete tools" do
        frame = partial(@gateway, @semantic)
        server = server(@gateway, [truncated(frame)])
        owner = self()

        events =
          semantic_invoke(@gateway, @mode, config(observer: &send(owner, {:event, &1})))
          |> Enum.to_list()
          |> semantic_events()

        lifecycle = collect_events()
        assert Enum.map(lifecycle, & &1.type) == [:attempt_started, :attempt_failed, :exhausted]
        assert_ids(lifecycle, 1)
        assert {:error, error} = List.last(events)
        assert error.reason == :stream_interrupted
        assert error.http_status == 200
        assert error.provider_request_id == "fixture-73"
        assert error.progress.raw_bytes == byte_size(frame)
        assert error.progress.observed == semantic_progress(@semantic, true)
        delivered = @semantic == :content or (@semantic == :reasoning and @mode == :legacy)
        assert error.progress.delivered == semantic_progress(@semantic, delivered, 0)
        assert error.wire_attempt == 1
        assert length(error.history) == 1
        assert length(GenServer.call(server, :requests)) == 1
        refute Enum.any?(events, &match?({:completed, _}, &1))
        refute Enum.any?(events, &match?({:tool_calls, _}, &1))
        refute inspect(error) =~ "sentinel"
        assert CompletionError.cause(error) != nil
      end
    end

    test "#{gateway} #{mode} keepalive bytes recover without semantic progress" do
      keepalive = if @gateway == Ollama, do: "\n", else: ": keepalive\n\n"
      owner = self()
      server = server(@gateway, [truncated(keepalive), success(@gateway)])

      events =
        semantic_invoke(@gateway, @mode, config(observer: &send(owner, {:event, &1})))
        |> Enum.to_list()
        |> semantic_events()

      assert hd(events) == {:content, "answer"}
      lifecycle = collect_events()
      assert Enum.map(lifecycle, & &1.type) == recovery_events()
      assert_ids(lifecycle, 2)
      failure = Enum.find(lifecycle, &(&1.type == :attempt_failed)).metadata
      assert failure.progress.raw_bytes == byte_size(keepalive)
      assert failure.progress.observed == semantic_progress(:content, false)
      [first, second] = GenServer.call(server, :requests)
      assert first == second
    end

    for phase <- [:active, :admission, :backoff] do
      @phase phase
      test "#{gateway} #{mode} cancellation during #{phase} sends no subsequent request" do
        owner = self()
        cancel = make_ref()
        response = if @phase == :active, do: :hold, else: http(503, "sentinel-error")
        server = server(@gateway, [response])

        opts =
          case @phase do
            :active ->
              []

            :admission ->
              [
                admission: fn context ->
                  send(owner, {:pending, context})
                  :pending
                end
              ]

            :backoff ->
              [
                sleeper: fn _ ->
                  send(owner, :sleeping)

                  receive do
                    :never -> :ok
                  end
                end
              ]
          end

        supervisor = start_supervised!(Task.Supervisor)

        task =
          Task.Supervisor.async_nolink(supervisor, fn ->
            invoke(
              @gateway,
              @mode,
              config([cancel_ref: cancel, observer: &send(owner, {:event, &1})] ++ opts)
            )
            |> Enum.to_list()
            |> semantic_events()
          end)

        assert_receive {:transport_request, first}, 2000

        case @phase do
          :admission -> assert_receive {:pending, _}, 2000
          :backoff -> assert_receive :sleeping, 2000
          :active -> :ok
        end

        send(task.pid, {:cancel, cancel})
        assert [{:error, error}] = semantic_events(Task.await(task, 2000))
        assert error.category == :cancellation or error.resend_permission == :cancelled
        assert error.wire_attempt == 1
        assert GenServer.call(server, :requests) == [first]
        lifecycle = collect_events()
        assert Enum.map(lifecycle, & &1.type) == cancellation_events(@phase)
        assert_ids(lifecycle, 1)
      end
    end

    for decision <- [:allow, :reject] do
      @decision decision
      test "#{gateway} #{mode} pending admission #{@decision} is asynchronous and never counts as a wire attempt" do
        owner = self()
        server = server(@gateway, [http(503, "sentinel-error"), success(@gateway)])
        supervisor = start_supervised!(Task.Supervisor)

        task =
          Task.Supervisor.async_nolink(supervisor, fn ->
            invoke(
              @gateway,
              @mode,
              config(
                observer: &send(owner, {:event, &1}),
                admission: fn context ->
                  send(owner, {:pending, context})
                  :pending
                end
              )
            )
            |> Enum.to_list()
            |> semantic_events()
          end)

        assert_receive {:transport_request, first}, 2000
        assert_receive {:pending, context}, 2000
        assert context.next_attempt == 2
        assert context.failure.wire_attempt == 1
        assert GenServer.call(server, :requests) == [first]
        send(context.reply_to, {:recovery_admission, context.ref, @decision})
        events = semantic_events(Task.await(task, 2000))
        lifecycle = collect_events()

        expected =
          if @decision == :allow,
            do: recovery_events(),
            else: [
              :attempt_started,
              :attempt_failed,
              :admission_pending,
              :admission_rejected,
              :exhausted
            ]

        assert Enum.map(lifecycle, & &1.type) == expected
        assert_ids(lifecycle, if(@decision == :allow, do: 2, else: 1))

        if @decision == :allow do
          assert hd(events) == {:content, "answer"}
          [^first, second] = GenServer.call(server, :requests)
          assert first == second
        else
          assert [{:error, error}] = events
          assert error.resend_permission == :rejected
          assert GenServer.call(server, :requests) == [first]
        end
      end
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX],
      caller <- [:broker, :session],
      status <- [400, 401, 403],
      truncated? <- [false, true],
      tracing <- [false, true] do
    @gateway gateway
    @caller caller
    @status status
    @truncated truncated?
    @tracing tracing
    @tag :permanent_tool_followup
    test "#{gateway} #{caller} completed tool then selected #{status} truncated #{truncated?} tracing #{tracing} fails without replay" do
      assert_permanent_tool_followup(@gateway, @caller, @status, @truncated, @tracing)
    end
  end

  defp assert_permanent_tool_followup(gateway, caller, status, truncated?, tracing) do
    owner = self()
    error_body = "permanent-tool-secret-π"
    failure = http(status, error_body)

    failure =
      if truncated?,
        do:
          String.replace(
            failure,
            "Content-Length: #{byte_size(error_body)}",
            "Content-Length: 999"
          ),
        else: failure

    responses = [tool_response(gateway), failure]
    server = server(gateway, responses)
    tool = %Mojentic.TestSupport.CountingTool{owner: owner}
    broker = Broker.new("gpt-4o", gateway)

    recovery = [
      retryable_categories: [:http, :transport],
      retryable_statuses: [400, 401, 403, 503],
      admission: fn context ->
        send(owner, {:forbidden_tool_admission, context})
        :allow
      end,
      sleeper: fn delay ->
        send(owner, {:forbidden_tool_backoff, delay})
        :ok
      end,
      observer: &send(owner, {:event, &1})
    ]

    recovery =
      if tracing,
        do:
          Keyword.put(recovery, :trace_observer, fn event ->
            send(owner, {:permanent_tool_trace, event})
            :ok
          end),
        else: recovery

    config = %{config(recovery) | max_tool_iterations: 1}
    session = ChatSession.new(broker, tools: [tool])
    original = ChatSession.messages(session)

    stream =
      case caller do
        :broker ->
          Broker.generate_stream(broker, [Message.user("sentinel-input")], [tool], config)

        :session ->
          {:ok, stream, handle} =
            ChatSession.send_stream(session, "sentinel-input", recovery: config.recovery)

          send(owner, {:permanent_tool_handle, handle})
          stream
      end

    assert [{:completed, _}, {:error, error}] = semantic_events(Enum.to_list(stream))
    assert error.http_status == status
    assert error.category == :http
    refute error.retry_eligible
    assert error.progress.raw_bytes == byte_size(error_body)
    assert CompletionError.received_evidence(error).body == error_body

    if truncated?,
      do:
        assert(
          match?(%{reason: :closed}, CompletionError.cause(error)) or
            CompletionError.cause(error) == :closed
        )

    lifecycle = collect_events()
    assert_permanent_tool_lifecycle(error, lifecycle)
    assert_receive {:tool_executed, %{"value" => "sentinel-tool"}}
    refute_received {:tool_executed, _}
    requests = assert_permanent_tool_history(server, gateway)

    assert_permanent_tool_finalization(
      caller,
      session,
      original,
      error,
      tracing,
      lifecycle,
      requests,
      responses
    )
  end

  defp assert_permanent_tool_history(server, gateway) do
    [first, second] = requests = GenServer.call(server, :requests)
    initial = body(first)["messages"]
    messages = body(second)["messages"]
    assert Enum.drop(messages, -2) == initial
    [assistant, result] = Enum.take(messages, -2)
    assert assistant["role"] == "assistant"
    assert [call] = assistant["tool_calls"]
    assert call["type"] == "function"
    assert call["function"]["name"] == "count"

    if gateway == Ollama do
      assert call["function"]["arguments"] == %{"value" => "sentinel-tool"}
      assert result["tool_calls"] == [call]
    else
      assert call["id"] == "call-17"
      assert Jason.decode!(call["function"]["arguments"]) == %{"value" => "sentinel-tool"}
      assert result["tool_call_id"] == call["id"]
    end

    assert result["role"] == "tool"
    assert result["content"] == Jason.encode!("tool-result-secret")
    assert Enum.count(messages, &(&1["role"] == "tool")) == 1
    requests
  end

  defp assert_permanent_tool_finalization(
         caller,
         session,
         original,
         error,
         tracing,
         lifecycle,
         requests,
         responses
       ) do
    traces = exact_messages(:permanent_tool_trace)

    if tracing do
      assert_stream_trace(traces, lifecycle, requests, responses)
      ids = trace_ids(error)

      assert [%{outcome: :failed, evidence: :available}] =
               Enum.filter(traces, &(&1.type == :response_end and &1.ids == ids))
    else
      assert traces == []
    end

    if caller == :session do
      assert_receive {:permanent_tool_handle, handle}
      assert ChatSession.finalize_stream(handle) == {:error, error}
      assert ChatSession.messages(session) == original
    end

    for safe <- [
          inspect(error),
          Jason.encode!(error),
          inspect(lifecycle),
          Jason.encode!(lifecycle)
        ] do
      refute safe =~ "secret"
      refute safe =~ "sentinel"
    end

    refute_received {:forbidden_tool_admission, _}
    refute_received {:forbidden_tool_backoff, _}
  end

  defp assert_permanent_tool_lifecycle(error, lifecycle) do
    assert_tool_failure_lifecycle(error, lifecycle)
    [failed] = Enum.filter(lifecycle, &(&1.type == :attempt_failed))
    [exhausted] = Enum.filter(lifecycle, &(&1.type == :exhausted))
    assert [Map.delete(failed.metadata, :history)] == error.history
    assert exhausted.metadata == failed.metadata

    assert failed.metadata == Mojentic.TestSupport.StreamEvidence.recovery_snapshot(error)
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX] do
    @gateway gateway
    for caller <- [:broker, :session], tracing <- [false, true] do
      @caller caller
      @tracing tracing
      @tag :tool_trace_review
      test "#{gateway} #{@caller} tracing #{@tracing} preserves exact tool history and follow-up interruption" do
        responses = [
          tool_response(@gateway),
          http(503, "sentinel-error"),
          truncated(partial(@gateway, :content))
        ]

        server = server(@gateway, responses)
        tool = %Mojentic.TestSupport.CountingTool{owner: self()}
        broker = Broker.new("gpt-4o", @gateway)
        owner = self()
        recovery = [observer: &send(owner, {:event, &1})]

        recovery =
          if @tracing do
            Keyword.put(recovery, :trace_observer, fn event ->
              send(owner, {:tool_trace, event})
              :ok
            end)
          else
            recovery
          end

        config = %{config(recovery) | max_tool_iterations: 1}
        session = ChatSession.new(broker, tools: [tool])
        original = ChatSession.messages(session)

        stream =
          case @caller do
            :broker ->
              Broker.generate_stream(broker, [Message.user("sentinel-input")], [tool], config)

            :session ->
              {:ok, stream, handle} =
                ChatSession.send_stream(session, "sentinel-input", recovery: config.recovery)

              send(owner, {:session_handle, handle})
              stream
          end

        assert [{:completed, _}, "sentinel-output", {:error, error}] =
                 semantic_events(Enum.to_list(stream))

        assert error.reason == :stream_interrupted
        assert error.http_status == 200
        assert error.progress.headers_received
        assert error.progress.raw_bytes == byte_size(partial(@gateway, :content))
        assert error.progress.observed.content
        assert error.progress.delivered.content
        lifecycle = collect_events()

        assert Enum.map(lifecycle, & &1.type) == [
                 :attempt_started,
                 :attempt_succeeded,
                 :attempt_started,
                 :attempt_failed,
                 :admission_pending,
                 :admission_allowed,
                 :backoff_started,
                 :retry_started,
                 :attempt_started,
                 :attempt_failed,
                 :exhausted
               ]

        [tool_attempt, followup, retry] =
          Enum.filter(lifecycle, &(&1.type == :attempt_started))

        assert Enum.map([tool_attempt, followup, retry], & &1.metadata.wire_attempt) == [1, 1, 2]
        assert tool_attempt.metadata.logical_request_id != followup.metadata.logical_request_id
        assert followup.metadata.logical_request_id == retry.metadata.logical_request_id
        assert followup.metadata.attempt_id != retry.metadata.attempt_id
        assert error.logical_request_id == retry.metadata.logical_request_id
        assert error.attempt_id == retry.metadata.attempt_id
        assert error.wire_attempt == 2

        assert Enum.map(error.history, &trace_ids/1) ==
                 Enum.map([followup, retry], &trace_ids(&1.metadata))

        assert Enum.map(error.history, & &1.http_status) == [503, 200]
        assert List.last(error.history).progress == error.progress
        assert_receive {:tool_executed, %{"value" => "sentinel-tool"}}
        refute_received {:tool_executed, _}
        [first, second, third] = requests = GenServer.call(server, :requests)
        assert second == third
        initial = body(first)["messages"]
        assert List.last(initial) == %{"role" => "user", "content" => "sentinel-input"}
        messages = body(second)["messages"]
        assert Enum.drop(messages, -2) == initial
        [assistant, result] = Enum.take(messages, -2)
        assert assistant["role"] == "assistant"
        assert length(assistant["tool_calls"]) == 1
        assert result["role"] == "tool"
        assert result["content"] == Jason.encode!("tool-result-secret")
        assert Enum.count(messages, &(&1["role"] == "tool")) == 1

        traces = exact_messages(:tool_trace)

        if @tracing do
          assert_stream_trace(traces, lifecycle, requests, responses)
        else
          assert traces == []
        end

        if @caller == :session do
          assert_receive {:session_handle, handle}
          assert ChatSession.finalize_stream(handle) == {:error, error}
          assert ChatSession.messages(session) == original
        end

        refute inspect(lifecycle) =~ "sentinel"
        refute inspect(error) =~ "sentinel"
      end
    end

    test "#{gateway} broker recovery does not replenish streaming tool depth" do
      server =
        server(@gateway, [
          tool_response(@gateway),
          http(503, "sentinel-error"),
          tool_response(@gateway)
        ])

      tool = %Mojentic.TestSupport.CountingTool{owner: self()}
      broker = Broker.new("gpt-4o", @gateway)

      assert [{:completed, _}, {:completed, _}, {:error, :max_tool_iterations_exceeded}] =
               Broker.generate_stream(broker, [Message.user("sentinel-input")], [tool], %{
                 config()
                 | max_tool_iterations: 1
               })
               |> Enum.to_list()
               |> semantic_events()

      assert_receive {:tool_executed, %{"value" => "sentinel-tool"}}
      refute_received {:tool_executed, _}
      [_, second, third] = GenServer.call(server, :requests)
      assert second == third
    end

    for mode <- [:legacy, :events] do
      @mode mode
      test "#{gateway} #{mode} consumer halt closes owned HTTP and recovery workers" do
        # One data frame followed by a pending socket keeps ownership observable.
        frame = partial(@gateway, :content)

        server =
          server(@gateway, [
            {:stream_hold,
             http(200, frame)
             |> String.replace("Content-Length: #{byte_size(frame)}", "Content-Length: 999999")}
          ])

        assert [{:content, "sentinel-output"}] =
                 semantic_invoke(@gateway, @mode, config()) |> Enum.take(1)

        assert GenServer.call(server, :closed_responses) == [:closed]
        assert length(GenServer.call(server, :requests)) == 1
      end
    end
  end

  defp tool_response(Ollama) do
    http(
      200,
      Jason.encode!(%{
        message: %{
          tool_calls: [%{function: %{name: "count", arguments: %{value: "sentinel-tool"}}}]
        },
        done: true,
        done_reason: "stop"
      }) <> "\n"
    )
  end

  defp tool_response(_) do
    http(
      200,
      sse(%{
        choices: [
          %{
            delta: %{
              tool_calls: [
                %{
                  index: 0,
                  id: "call-17",
                  function: %{name: "count", arguments: ~s({"value":"sentinel-tool"})}
                }
              ]
            },
            finish_reason: "tool_calls"
          }
        ]
      }) <> "data: [DONE]\n\n"
    )
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX], mode <- [:legacy, :events] do
    @gateway gateway
    @mode mode
    test "#{gateway} #{mode} Retry-After ceiling refuses resend and preserves original HTTP failure" do
      server = server(@gateway, [http(429, "sentinel-error", "Retry-After: 11\r\n")])

      assert [{:error, error}] =
               semantic_invoke(@gateway, @mode, config(delay_ceiling: 100))
               |> Enum.to_list()
               |> semantic_events()

      assert error.http_status == 429
      assert error.retry_after == {:delay_seconds, 11}
      assert error.resend_permission == :retry_after_ceiling
      assert error.wire_attempt == 1
      assert length(GenServer.call(server, :requests)) == 1
    end

    test "#{gateway} #{mode} cancellation after delivery preserves exact semantic and raw progress" do
      frame = partial(@gateway, :content)

      response =
        String.replace(
          http(200, frame),
          "Content-Length: #{byte_size(frame)}",
          "Content-Length: 999999"
        )

      server = server(@gateway, [{:stream_hold, response}])
      owner = self()
      cancel = make_ref()
      supervisor = start_supervised!(Task.Supervisor)

      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          semantic_invoke(@gateway, @mode, config(cancel_ref: cancel))
          |> Stream.each(fn item -> send(owner, {:delivered, item}) end)
          |> Enum.to_list()
          |> semantic_events()
        end)

      assert_receive {:delivered, {:content, "sentinel-output"}}, 2000
      send(task.pid, {:cancel, cancel})

      assert [{:content, "sentinel-output"}, {:error, error}] =
               semantic_events(Task.await(task, 2000))

      assert error.category == :cancellation
      assert error.reason == :stream_interrupted
      assert error.progress.observed == semantic_progress(:content, true)
      assert error.progress.delivered == semantic_progress(:content, true)
      assert error.progress.raw_bytes == byte_size(frame)
      assert GenServer.call(server, :closed_responses) == [:closed]
      assert length(GenServer.call(server, :requests)) == 1
    end

    test "#{gateway} #{mode} broker default tracing and lifecycle serialization exclude sentinel payloads" do
      owner = self()
      tracer = start_supervised!({Mojentic.Tracer.TracerSystem, []})
      _server = server(@gateway, [truncated(partial(@gateway, :content))])
      broker = Broker.new("gpt-4o", @gateway, tracer: tracer)
      config = config(observer: &send(owner, {:event, &1}))

      logs =
        ExUnit.CaptureLog.capture_log(fn ->
          stream =
            if @mode == :events,
              do: Broker.generate_stream_events(broker, [Message.user("sentinel-input")], config),
              else: Broker.generate_stream(broker, [Message.user("sentinel-input")], nil, config)

          assert {:error, error} = stream |> Enum.to_list() |> semantic_events() |> List.last()
          refute inspect(error) =~ "sentinel"
          refute Jason.encode!(error) =~ "sentinel"
        end)

      assert Mojentic.Tracer.TracerSystem.get_events(tracer) == []
      refute logs =~ "sentinel"
      refute inspect(collect_events()) =~ "sentinel"
    end

    for status <- [400, 401] do
      @status status
      test "#{gateway} #{mode} HTTP #{status} cannot become retryable through caller selection" do
        server = server(@gateway, [http(@status, "sentinel-error")])

        assert [{:error, error}] =
                 semantic_invoke(@gateway, @mode, config(retryable_statuses: [@status]))
                 |> Enum.to_list()
                 |> semantic_events()

        assert error.http_status == @status
        assert error.wire_attempt == 1
        assert length(GenServer.call(server, :requests)) == 1
      end
    end
  end

  for gateway <- [Ollama, OMLX], mode <- [:legacy, :events] do
    @gateway gateway
    @mode mode
    test "#{gateway} #{mode} ambiguous local failure requires admission by default" do
      server = server(@gateway, [http(503, "sentinel-error")])
      config = CompletionConfig.new(recovery: [max_attempts: 2, base_delay: 0])

      assert [{:error, error}] =
               semantic_invoke(@gateway, @mode, config) |> Enum.to_list() |> semantic_events()

      assert error.resend_permission == :admission_required
      assert error.acceptance == :unknown
      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  for gateway <- [OpenAIChatCompletions, OMLX] do
    @gateway gateway
    test "#{gateway} completed tool deltas followed by wire failure expose progress without execution" do
      response = tool_response(@gateway)
      [_, frames] = String.split(response, "\r\n\r\n", parts: 2)
      frame = String.replace(frames, "data: [DONE]\n\n", "")
      server = server(@gateway, [truncated(frame)])
      tool = %Mojentic.TestSupport.CountingTool{owner: self()}
      broker = Broker.new("gpt-4o", @gateway)

      assert [{:error, error}] =
               Broker.generate_stream(broker, [Message.user("sentinel-input")], [tool], config())
               |> Enum.to_list()
               |> semantic_events()

      assert error.reason == :stream_interrupted

      assert error.progress.observed == %{
               content: false,
               reasoning: false,
               tool_fragments: 1,
               completed_tool_calls: 1
             }

      assert error.progress.delivered == %{
               content: false,
               reasoning: false,
               tool_fragments: 0,
               completed_tool_calls: 1
             }

      assert error.progress.raw_bytes == byte_size(frame)
      refute_received {:tool_executed, _}
      assert length(GenServer.call(server, :requests)) == 1
    end
  end

  for mode <- [:legacy, :events] do
    @mode mode
    test "Ollama #{mode} final frame without newline retains exact raw byte count" do
      response = success(Ollama)
      [_, frame] = String.split(response, "\r\n\r\n", parts: 2)
      frame = String.trim_trailing(frame, "\n")
      server(Ollama, [http(200, frame)])

      assert hd(semantic_invoke(Ollama, @mode, config()) |> Enum.to_list() |> semantic_events()) ==
               {:content, "answer"}
    end
  end

  for gateway <- [OpenAIChatCompletions, Ollama, OMLX], mode <- [:legacy, :events] do
    @gateway gateway
    @mode mode
    test "#{gateway} #{mode} consuming process death closes its correlated response" do
      frame = partial(@gateway, :content)

      response =
        String.replace(
          http(200, frame),
          "Content-Length: #{byte_size(frame)}",
          "Content-Length: 999999"
        )

      server = server(@gateway, [{:stream_hold, response}])
      owner = self()
      supervisor = start_supervised!(Task.Supervisor)

      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          semantic_invoke(@gateway, @mode, config())
          |> Stream.each(fn item -> send(owner, {:delivered, item}) end)
          |> Enum.to_list()
          |> semantic_events()
        end)

      assert_receive {:delivered, {:content, "sentinel-output"}}, 2000
      monitor = Process.monitor(task.pid)
      Process.exit(task.pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, _, :killed}
      assert_receive {:transport_request, request}
      assert_receive {:transport_closed, ^request}, 2000
      assert GenServer.call(server, :closed_responses) == [:closed]
      assert length(GenServer.call(server, :requests)) == 1
    end

    test "#{gateway} #{mode} recovery deadline is not a total active generation timeout" do
      clock = start_supervised!({Agent, fn -> 0 end})
      server = server(@gateway, [:hold])
      supervisor = start_supervised!(Task.Supervisor)
      config = config(deadline: 100, clock: fn -> Agent.get(clock, & &1) end)

      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          semantic_invoke(@gateway, @mode, config) |> Enum.to_list() |> semantic_events()
        end)

      assert_receive {:transport_request, request}, 2000
      Agent.update(clock, fn _ -> 1000 end)
      assert :ok = GenServer.call(server, {:release, success(@gateway)})
      assert hd(semantic_events(Task.await(task, 2000))) == {:content, "answer"}
      assert GenServer.call(server, :requests) == [request]
    end
  end

  for mode <- [:legacy, :events] do
    @mode mode
    @tag :boundary_correction
    test "Ollama #{@mode} EOF observation exception retains progress without synthetic bytes" do
      content = partial(Ollama, :content)
      reasoning = partial(Ollama, :reasoning)

      chunk =
        content <> reasoning <> String.trim_trailing(malformed(Ollama, %{tool_calls: 7}), "\n")

      server = server(Ollama, [http(200, chunk)])
      owner = self()

      events =
        semantic_invoke(Ollama, @mode, config(observer: &send(owner, {:event, &1})))
        |> Enum.to_list()
        |> semantic_events()

      expected =
        if @mode == :legacy,
          do: [{:content, "sentinel-output"}, {:thinking, "sentinel-reasoning"}],
          else: [{:content, "sentinel-output"}]

      assert Enum.drop(events, -1) == expected
      assert {:error, error} = List.last(events)

      assert_parser_progress(
        error,
        byte_size(chunk),
        %{content: true, reasoning: true, tool_fragments: 0, completed_tool_calls: 0},
        %{content: true, reasoning: @mode == :legacy, tool_fragments: 0, completed_tool_calls: 0},
        server
      )

      assert_failure_lifecycle(error, collect_events())
    end
  end

  defp fragmented_tools(gateway, stage) do
    calls =
      for index <- 0..1 do
        function =
          if stage == :start,
            do: %{name: "count", arguments: "{\"value\":"},
            else: %{arguments: "\"sentinel-tool-#{index}\"}"}

        %{index: index, id: "call-#{index}", function: function}
      end

    if gateway == Ollama do
      Jason.encode!(%{
        message: %{tool_calls: calls},
        done: stage == :finish,
        done_reason: if(stage == :finish, do: "stop")
      }) <> "\n"
    else
      sse(%{
        choices: [
          %{delta: %{tool_calls: calls}, finish_reason: if(stage == :finish, do: "tool_calls")}
        ]
      })
    end
  end

  defp malformed(Ollama, delta), do: Jason.encode!(%{message: delta, done: false}) <> "\n"
  defp malformed(_gateway, delta), do: sse(%{choices: [%{delta: delta}]})

  defp assert_parser_progress(error, bytes, observed, delivered, server) do
    assert error.progress == %{
             headers_received: true,
             raw_bytes: bytes,
             observed: observed,
             delivered: delivered
           }

    assert error.reason == :stream_interrupted
    assert error.category == :protocol
    assert error.phase == :streaming
    assert error.http_status == 200
    assert error.provider_request_id == "fixture-73"
    assert error.retry_eligible == false
    assert error.resend_permission == :not_granted
    assert error.wire_attempt == 1
    assert [history] = error.history
    assert history.progress == error.progress
    assert history.logical_request_id == error.logical_request_id
    assert history.attempt_id == error.attempt_id
    assert history.wire_attempt == 1
    assert length(GenServer.call(server, :requests)) == 1

    if error.provider == :ollama do
      assert CompletionError.cause(error) in [:invalid_stream_event, :unexpected_tool_calls]
    else
      assert {:parser_failure, _exception} = CompletionError.cause(error)
    end

    for safe <- [
          inspect(error),
          Jason.encode!(error),
          inspect(CompletionError.safe_metadata(error))
        ] do
      refute safe =~ "sentinel"
    end
  end

  defp assert_failure_lifecycle(error, events) do
    assert Enum.map(events, & &1.type) == [:attempt_started, :attempt_failed, :exhausted]
    assert_ids(events, 1)
    [started, failed, exhausted] = events

    for event <- [started, failed, exhausted] do
      assert event.metadata.attempt_id == error.attempt_id
      assert event.metadata.logical_request_id == error.logical_request_id
    end

    assert failed.metadata.progress == error.progress
    assert exhausted.metadata.progress == error.progress
    refute inspect(events) =~ "sentinel"
  end

  defp assert_private_tool_failure(gateway) do
    server = server(gateway, [tool_response(gateway), truncated(partial(gateway, :content))])
    owner = self()
    tracer = start_supervised!(Mojentic.Tracer.TracerSystem)

    tool = %Mojentic.TestSupport.CountingTool{
      owner: owner,
      result: {:error, "sentinel-tool-error"}
    }

    broker = Broker.new("gpt-4o", gateway, tracer: tracer)

    logs =
      ExUnit.CaptureLog.capture_log(fn ->
        events =
          Broker.generate_stream(
            broker,
            [Message.user("sentinel-input")],
            [tool],
            config(observer: &send(owner, {:event, &1}))
          )
          |> Enum.to_list()
          |> semantic_events()

        send(owner, {:output, events})
      end)

    assert_receive {:output, [{:completed, _}, "sentinel-output", {:error, error}]}
    assert error.reason == :stream_interrupted
    assert_receive {:tool_executed, %{"value" => "sentinel-tool"}}
    refute_received {:tool_executed, _}
    assert_tool_followup(server)
    records = Mojentic.Tracer.get_events(tracer)
    assert records == []
    lifecycle = collect_events()

    assert_tool_failure_lifecycle(error, lifecycle)

    for captured <- [
          logs,
          inspect(records),
          inspect(error),
          Jason.encode!(error),
          inspect(CompletionError.safe_metadata(error)),
          inspect(lifecycle)
        ] do
      refute captured =~ "sentinel"
    end
  end

  defp assert_tool_followup(server) do
    [first, followup] = GenServer.call(server, :requests)
    assert body(first)["messages"] == [%{"role" => "user", "content" => "sentinel-input"}]
    messages = body(followup)["messages"]
    assert length(messages) == 3
    assert [tool_message] = Enum.filter(messages, &(&1["role"] == "tool"))
    assert Jason.decode!(tool_message["content"]) == %{"error" => inspect("sentinel-tool-error")}
    assert inspect(messages) =~ "sentinel-tool"
  end

  defp assert_tool_failure_lifecycle(error, lifecycle) do
    assert Enum.map(lifecycle, & &1.type) == [
             :attempt_started,
             :attempt_succeeded,
             :attempt_started,
             :attempt_failed,
             :exhausted
           ]

    [tool_attempt, followup_attempt] = Enum.filter(lifecycle, &(&1.type == :attempt_started))
    assert tool_attempt.metadata.wire_attempt == 1
    assert followup_attempt.metadata.wire_attempt == 1

    assert tool_attempt.metadata.logical_request_id !=
             followup_attempt.metadata.logical_request_id

    assert tool_attempt.metadata.attempt_id != followup_attempt.metadata.attempt_id
    assert followup_attempt.metadata.logical_request_id == error.logical_request_id
    assert followup_attempt.metadata.attempt_id == error.attempt_id
    assert [history] = error.history
    assert history.progress == error.progress
  end

  defp config(opts \\ []) do
    recovery =
      Keyword.merge(
        [max_attempts: 2, base_delay: 0, admission: fn _ -> :allow end, sleeper: fn _ -> :ok end],
        opts
      )

    CompletionConfig.new(recovery: recovery)
  end

  defp semantic_events(events),
    do:
      Enum.reject(events, fn
        {kind, _} when kind in [:progress, :metrics] -> true
        _ -> false
      end)

  # Older contracts assert semantic content and exact lifecycle/socket behavior.
  # New telemetry contracts below assert the complete, unfiltered event sequence.
  defp semantic_invoke(gateway, mode, config),
    do:
      invoke(gateway, mode, config)
      |> Stream.reject(fn {kind, _} -> kind in [:progress, :metrics] end)

  defp invoke(gateway, :events, config),
    do: gateway.complete_stream_events("gpt-4o", [Message.user("sentinel-input")], config)

  defp invoke(gateway, :legacy, config),
    do: gateway.complete_stream("gpt-4o", [Message.user("sentinel-input")], nil, config)

  defp server(gateway, responses) do
    server = start_supervised!({ScriptedTransport, {self(), responses}})
    assert_receive {:transport_id, port}
    host = "http://127.0.0.1:#{port}"

    case gateway do
      OpenAIChatCompletions -> System.put_env("OPENAI_API_ENDPOINT", host <> "/v1")
      Ollama -> System.put_env("OLLAMA_HOST", host)
      OMLX -> System.put_env("OMLX_HOST", host)
    end

    System.put_env("OPENAI_API_KEY", "sentinel-credential")
    System.put_env("OMLX_API_KEY", "sentinel-credential")
    server
  end

  defp body(request),
    do: request |> String.split("\r\n\r\n", parts: 2) |> List.last() |> Jason.decode!()

  defp http(status, body, headers \\ ""),
    do:
      "HTTP/1.1 #{status} Result\r\nContent-Type: text/event-stream\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\nX-Request-ID: fixture-73\r\n#{headers}\r\n#{body}"

  defp truncated(body),
    do:
      String.replace(
        http(200, body),
        "Content-Length: #{byte_size(body)}",
        "Content-Length: #{byte_size(body) + 100}"
      )

  defp sse(object), do: "data: #{Jason.encode!(object)}\n\n"

  defp success(Ollama),
    do:
      http(
        200,
        Jason.encode!(%{message: %{content: "answer"}, done: true, done_reason: "stop"}) <> "\n"
      )

  defp success(_),
    do:
      http(
        200,
        sse(%{choices: [%{delta: %{content: "answer"}, finish_reason: "stop"}]}) <>
          "data: [DONE]\n\n"
      )

  defp partial(gateway, semantic) do
    delta =
      case semantic do
        :content ->
          %{content: "sentinel-output"}

        :reasoning ->
          %{reasoning_content: "sentinel-reasoning", thinking: "sentinel-reasoning"}

        :tools ->
          %{
            tool_calls: [
              %{
                index: 0,
                id: "call-1",
                function: %{name: "count", arguments: "sentinel-fragment"}
              }
            ]
          }
      end

    if gateway == Ollama,
      do: Jason.encode!(%{message: delta, done: false}) <> "\n",
      else: sse(%{choices: [%{delta: delta}]})
  end

  defp semantic_progress(kind, present, fragments \\ 1),
    do: %{
      content: kind == :content and present,
      reasoning: kind == :reasoning and present,
      tool_fragments: if(kind == :tools and present, do: fragments, else: 0),
      completed_tool_calls: 0
    }

  defp collect_events do
    receive do
      {:event, event} -> [event | collect_events()]
    after
      0 -> []
    end
  end

  defp recovery_events,
    do: [
      :attempt_started,
      :attempt_failed,
      :admission_pending,
      :admission_allowed,
      :backoff_started,
      :retry_started,
      :attempt_started,
      :attempt_succeeded
    ]

  defp cancellation_events(:active), do: [:attempt_started, :attempt_failed, :cancelled]

  defp cancellation_events(:admission),
    do: [:attempt_started, :attempt_failed, :admission_pending, :admission_rejected, :cancelled]

  defp cancellation_events(:backoff),
    do: [
      :attempt_started,
      :attempt_failed,
      :admission_pending,
      :admission_allowed,
      :backoff_started,
      :cancelled
    ]

  defp trace_ids(metadata),
    do: Map.take(metadata, [:logical_request_id, :attempt_id, :wire_attempt])

  defp assert_wire_request(event, wire, metadata) do
    [headers, encoded] = String.split(wire, "\r\n\r\n", parts: 2)
    assert event.body == encoded
    assert event.method == :post
    assert event.ids == trace_ids(metadata)
    assert event.ids.logical_request_id =~ ~r/\A[0-9a-f-]{36}\z/
    assert event.ids.attempt_id =~ ~r/\A[0-9a-f-]{36}\z/

    received_headers =
      for line <- tl(String.split(headers, "\r\n")) do
        [key, value] = String.split(line, ": ", parts: 2)
        {String.downcase(key), value}
      end

    for {key, value} <- event.headers do
      assert {String.downcase(key), value} in received_headers
    end
  end

  defp assert_stream_trace(traces, lifecycle, requests, responses) do
    starts = Enum.filter(lifecycle, &(&1.type == :attempt_started))
    captures = Enum.filter(traces, &(&1.type == :request))
    assert Enum.map(captures, & &1.ids) == Enum.map(starts, &trace_ids(&1.metadata))

    for {{capture, start}, {wire, response}} <-
          Enum.zip(Enum.zip(captures, starts), Enum.zip(requests, responses)) do
      assert_wire_request(capture, wire, start.metadata)
      [_, expected_body] = String.split(response, "\r\n\r\n", parts: 2)
      [_, status] = Regex.run(~r/^HTTP\/1\.1 (\d+)/, response)
      events = Enum.filter(traces, &(&1.ids == capture.ids))
      [headers] = Enum.filter(events, &(&1.type == :response_headers))
      assert headers.status == String.to_integer(status)
      assert {"x-request-id", "fixture-73"} in headers.headers

      assert Enum.filter(events, &(&1.type == :response_data))
             |> Enum.map(& &1.body)
             |> IO.iodata_to_binary() == expected_body
    end
  end

  defp assert_ids(events, attempts) do
    starts = Enum.filter(events, &(&1.type == :attempt_started))
    assert Enum.map(starts, & &1.metadata.wire_attempt) == Enum.to_list(1..attempts)
    assert length(Enum.uniq(Enum.map(starts, & &1.metadata.attempt_id))) == attempts
    assert length(Enum.uniq(Enum.map(starts, & &1.metadata.logical_request_id))) == 1

    for event <- events, event.type not in [:retry_started] do
      assert Enum.any?(starts, &(&1.metadata.attempt_id == event.metadata.attempt_id))
    end
  end
end
