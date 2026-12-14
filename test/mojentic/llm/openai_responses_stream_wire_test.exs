defmodule Mojentic.LLM.OpenAIResponsesStreamWireTest do
  # The rules of OPENAI-RESPONSES.md for streams, through both streaming APIs,
  # with and without recovery.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mojentic.TestSupport.OpenAIResponsesFixtures

  alias Mojentic.LLM.{Broker, CompletionConfig, CompletionError, Message, NativeItems, ToolCall}
  alias Mojentic.LLM.Gateways.OpenAI
  alias Mojentic.TestSupport.OpenAIResponsesFixtures.LookupBalance
  alias Mojentic.TestSupport.ScriptedTransport
  alias Mojentic.Tracer.TracerSystem

  @moduletag capture_log: true
  @model "gpt-6.2-sol"
  @hello [Message.user("hello")]
  @plain [[], [recovery: []]]

  defp stream(:legacy, config),
    do: OpenAI.complete_stream(@model, @hello, nil, CompletionConfig.new(config))

  defp stream(:events, config),
    do: OpenAI.complete_stream_events(@model, @hello, CompletionConfig.new(config))

  defp play(responses, mode, config \\ []) do
    server = start_transport(responses)
    events = mode |> stream(config) |> Enum.to_list()
    sent = requests(server)
    stop_supervised!(ScriptedTransport)
    {events, sent}
  end

  defp tool, do: %LookupBalance{owner: self()}
  defp text(events), do: for({:content, text} <- events, into: "", do: text)
  defp delta(text), do: event("response.output_text.delta", %{delta: text})
  defp arguments(text), do: event("response.function_call_arguments.delta", %{delta: text})

  # The provider error or protocol reason, from each shape that can carry it.
  defp reason([{:error, %CompletionError{} = error}]), do: CompletionError.cause(error)
  defp reason([{:error, {:stream_error, reason, _evidence}}]), do: reason
  defp reason([{:error, reason}]), do: reason

  describe "a text stream" do
    for mode <- [:legacy, :events], config <- @plain, size <- [1, 7, 4096] do
      @mode mode
      @config config
      @size size
      test "#{mode} with #{inspect(config)} in #{size}-byte chunks ends with response.completed" do
        {events, [request]} = play([sse(read("stream_text.sse"), @size)], @mode, @config)

        assert path(request) == "/v1/responses"

        assert body(request) == %{
                 "model" => @model,
                 "input" => [%{"role" => "user", "content" => "hello"}],
                 "store" => false,
                 "stream" => true
               }

        assert [{:completed, evidence}] = Enum.reject(events, &match?({:content, _}, &1))
        assert List.last(events) == {:completed, evidence}
        [%{"text" => text}] = List.last(evidence.native_items.items)["content"]
        assert text(events) == text and text != ""
        assert evidence.finish_reason == "stop"
        assert evidence.provider_model == @model
        assert evidence.usage["output_tokens"] > 0
        assert %{"id" => "resp_" <> _, "status" => "completed"} = evidence.metadata
      end
    end

    test "unknown events, comments and reasoning are ignored" do
      unknown =
        ": comment\n" <>
          event("response.hologram.delta", %{delta: "ghost"}) <>
          event("response.reasoning_summary_text.delta", %{delta: "ghost"}) <> delta("")

      body = unknown <> delta("hi") <> unknown <> terminal(response("tool_round_3"))

      for mode <- [:legacy, :events], config <- @plain do
        assert {[{:content, "hi"}, {:completed, _}], _} = play([sse(body)], mode, config)
      end
    end
  end

  describe "a tool call stream" do
    for config <- @plain do
      @config config
      test "legacy with #{inspect(config)} gives one call and the complete native items" do
        {events, _} = play([sse(read("stream_tool_call.sse"), 100)], :legacy, @config)
        assert [{:tool_calls, [call]}, {:completed, evidence}] = events

        assert %ToolCall{id: "call_" <> _, name: "lookup_balance", arguments: arguments} = call
        assert arguments == %{"account" => 1153}
        assert evidence.finish_reason == "tool_calls"

        assert %NativeItems{api: "openai_responses", model: @model, items: items} =
                 evidence.native_items

        assert items == terminal_response("stream_tool_call")["output"]

        # The earlier event has a different, incomplete value.
        assert [added | _] = for(%{"item" => item} <- events_in("stream_tool_call"), do: item)
        assert hd(items)["encrypted_content"] != added["encrypted_content"]
      end

      test "events with #{inspect(config)} reports an unexpected tool call" do
        {events, [_only_one]} = play([sse(read("stream_tool_call.sse"))], :events, @config)
        assert reason(events) == :unexpected_tool_calls
      end

      test "events with #{inspect(config)} reports a call that only the terminal event has" do
        {events, _} = play([sse(terminal(response("tool_round_1")))], :events, @config)
        assert reason(events) == :unexpected_tool_calls
      end

      test "the broker with #{inspect(config)} sends the captured requests" do
        server =
          start_transport([
            sse(terminal(response("tool_round_1"))),
            sse(terminal(response("tool_round_2"))),
            sse(delta("Both balances.") <> terminal(response("tool_round_3")))
          ])

        events =
          Broker.new(@model, OpenAI)
          |> Broker.generate_stream(
            [Message.user(prompt())],
            [tool()],
            CompletionConfig.new(@config)
          )
          |> Enum.to_list()

        assert Enum.filter(events, &is_binary/1) == ["Both balances."]

        assert Enum.map(bodies(server), & &1["input"]) ==
                 Enum.map(1..3, &request("tool_round_#{&1}")["input"])

        assert_received {:balance_looked_up, 1153}
        assert_received {:balance_looked_up, 857}
        refute_received {:balance_looked_up, _}
      end
    end
  end

  describe "a stream that does not complete" do
    for mode <- [:legacy, :events], config <- @plain do
      @mode mode
      @config config
      test "#{mode} with #{inspect(config)} reports length for a truncated response" do
        {events, [_only_one]} = play([sse(read("stream_truncated.sse"))], @mode, @config)
        assert {:incomplete_completion, evidence} = reason(events)
        assert evidence.finish_reason == "length"
        assert evidence.usage["total_tokens"] == 0
        assert evidence.metadata["incomplete_details"] == %{"reason" => "max_output_tokens"}
      end

      test "#{mode} with #{inspect(config)} is incomplete_stream before the terminal event" do
        whole = read("stream_text.sse")
        [before_terminal, _] = String.split(whole, "event: response.completed")

        # The second cut leaves the whole terminal object, without the end of its line.
        for cut <- [before_terminal, String.trim_trailing(whole), ""] do
          {events, [_only_one]} = play([sse(cut)], @mode, @config)
          {content, last} = Enum.split_while(events, &match?({:content, _}, &1))
          assert reason(last) in [:incomplete_stream, {:incomplete_stream, nil}]
          assert content == [] == (cut == "")
        end
      end

      test "#{mode} with #{inspect(config)} reports provider failures (constructed)" do
        failed = terminal(constructed_failure())
        error = event("error", %{code: "server_error", message: "Failed.", param: nil})

        for body <- [failed, error] do
          {events, [_only_one]} = play([sse(body)], @mode, @config)
          assert {:provider_error, %{"code" => "server_error"}} = reason(events)
        end
      end

      test "#{mode} with #{inspect(config)} rejects events that it cannot read" do
        bad_call = %{"type" => "function_call", "call_id" => "c", "name" => "n"}
        no_arguments = %{response("tool_round_1") | "output" => [bad_call]}

        for {body, expected} <- [
              {"data: {broken\n\n", :invalid_stream_event},
              {"data: [DONE]\n\n", :invalid_stream_event},
              {terminal(no_arguments), :invalid_stream_event},
              {delta(%{"not" => "text"}), :invalid_stream_content}
            ] do
          {events, _} = play([sse(body)], @mode, @config)
          assert reason(events) == expected
        end
      end
    end

    for config <- @plain do
      @config config
      test "the broker with #{inspect(config)} yields the failure and runs no tool" do
        [before_terminal, _] =
          String.split(read("stream_tool_call.sse"), "event: response.completed")

        incomplete = terminal(constructed_incomplete_tool_call())

        for body <- [before_terminal, incomplete, terminal(constructed_failure())] do
          server = start_transport([sse(body)])

          events =
            Broker.new(@model, OpenAI)
            |> Broker.generate_stream(@hello, [tool()], CompletionConfig.new(@config))
            |> Enum.to_list()

          assert [{:error, _}] = events
          assert [_only_one] = requests(server)
          stop_supervised!(ScriptedTransport)
        end

        refute_received {:balance_looked_up, _}
      end
    end

    for mode <- [:legacy, :events] do
      @mode mode
      test "#{mode} returns HTTP 400 as the provider error, and sends nothing again" do
        failure = http(response("error_orphan_tool_output"), 400)
        {events, [_only_one]} = play([failure], @mode)
        assert {:provider_error, %{status: 400}} = reason(events)

        {[{:error, error}], [request]} = play([failure], @mode, recovery: [])
        assert path(request) == "/v1/responses"
        assert %CompletionError{provider: :openai, http_status: 400} = error
      end
    end
  end

  describe "recovery" do
    defp admit_all, do: [recovery: [max_attempts: 2, admission: fn _ -> :allow end]]

    for mode <- [:legacy, :events] do
      @mode mode
      test "#{mode} sends an identical body again after a failure without output" do
        busy = http(~s({"error":{"message":"busy"}}), 503)
        good = sse(read("stream_text.sse"))
        {events, [first, second]} = play([busy, good], @mode, admit_all())
        assert raw_body(first) == raw_body(second)
        assert {:completed, %{finish_reason: "stop"}} = List.last(events)
      end

      test "#{mode} counts reasoning and unknown events as raw progress only" do
        body = event("response.reasoning_summary_text.delta", %{delta: "ghost"})
        cut = {:stream_error, open_sse(body), :closed}
        {events, [_, _]} = play([cut, sse(read("stream_text.sse"))], @mode, admit_all())
        assert {:completed, _} = List.last(events)
      end

      test "#{mode} never sends a request again after text or a tool fragment" do
        for {body, observed} <- [
              {delta("partial"), %{content: true, tool_fragments: 0}},
              {arguments("{"), %{content: false, tool_fragments: 1}}
            ] do
          cut = {:stream_error, open_sse(body), :closed}
          {events, [_only_one]} = play([cut], @mode, admit_all())
          assert {:error, %CompletionError{progress: progress}} = List.last(events)
          assert Map.take(progress.observed, [:content, :tool_fragments]) == observed
        end
      end
    end

    test "cancellation after events arrived reports what they contained" do
      body = delta("partial") <> arguments("{")
      start_transport([{:stream_hold, open_sse(body)}])
      owner = self()
      cancel = make_ref()

      hold = fn
        %{type: :response_data} ->
          send(owner, :received)
          receive do: (:never -> :ok)

        _ ->
          :ok
      end

      config = [recovery: [cancel_ref: cancel, trace_observer: hold]]
      task = Task.async(fn -> :legacy |> stream(config) |> Enum.to_list() end)
      assert_receive :received
      send(task.pid, {:cancel, cancel})

      assert [{:error, %CompletionError{category: :cancellation, progress: progress}}] =
               Task.await(task)

      assert %{content: true, tool_fragments: 1} = progress.observed
      assert %{content: false, tool_fragments: 0} = progress.delivered
    end

    test "a complete tool call that was received is observed progress" do
      [before_terminal, _] =
        String.split(read("stream_tool_call.sse"), "event: response.completed")

      cut = {:stream_error, open_sse(before_terminal), :closed}
      {[{:error, error}], _} = play([cut], :legacy, admit_all())
      assert %{completed_tool_calls: 1, tool_fragments: 6} = error.progress.observed
      assert %{completed_tool_calls: 0, tool_fragments: 0} = error.progress.delivered
    end
  end

  describe "first-token timing" do
    setup do
      previous = Application.get_env(:mojentic, :monotonic_clock)
      Application.put_env(:mojentic, :monotonic_clock, Mojentic.MonotonicClockMock)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:mojentic, :monotonic_clock, previous),
          else: Application.delete_env(:mojentic, :monotonic_clock)
      end)
    end

    # The clock is read at dispatch, at the first semantic delta and at the end.
    defp set_clock(times) do
      times = start_supervised!({Agent, fn -> times end}, id: make_ref())
      Mox.set_mox_global()
      pop = fn [time | rest] -> {time, rest} end
      Mox.stub(Mojentic.MonotonicClockMock, :now, fn -> Agent.get_and_update(times, pop) end)
    end

    for config <- @plain,
        {name, first, kind} <- [{"text", :delta, :content}, {"arguments", :arguments, :tool_call}] do
      @config config
      @first first
      @kind kind
      test "with #{inspect(config)} starts at the first nonempty #{name} delta" do
        set_clock([100, 125, 180])

        first = if @first == :delta, do: delta("a"), else: arguments("{")

        body =
          event("response.output_item.added", %{item: %{type: "reasoning"}}) <>
            event("response.reasoning_summary_text.delta", %{delta: "thinking"}) <>
            delta("") <> arguments("") <> first <> terminal(response("tool_round_3"))

        {events, _} = play([sse(body)], :events, @config)
        assert {:completed, %{metadata: metadata}} = List.last(events)

        assert Map.take(metadata, [
                 :time_to_first_token_ms,
                 :first_token_kind,
                 :request_duration_ms
               ]) ==
                 %{time_to_first_token_ms: 25, first_token_kind: @kind, request_duration_ms: 80}
      end
    end

    test "is absent when the stream has no text or arguments" do
      set_clock([100, 180])

      {[{:error, {:incomplete_completion, evidence}}], _} =
        play([sse(read("stream_truncated.sse"))], :events)

      assert evidence.metadata.request_duration_ms == 80
      refute Map.has_key?(evidence.metadata, :time_to_first_token_ms)
    end
  end

  test "the single-turn events API traces the API and no native items" do
    tracer = start_supervised!(TracerSystem)
    start_transport([sse(read("stream_text.sse"))])
    broker = Broker.new(@model, OpenAI, tracer: tracer)
    broker |> Broker.generate_stream_events(@hello) |> Stream.run()

    assert [call, result] = TracerSystem.get_events(tracer)
    assert call.metadata == %{api: "responses"}
    assert %{"status" => "completed", api: "responses"} = result.metadata
    refute inspect([call, result], limit: :infinity, structs: false) =~ "encrypted"
  end

  test "failures and logs omit native items" do
    sentinel = "SENTINEL-ENCRYPTED"
    reasoning = %{"type" => "reasoning", "encrypted_content" => sentinel}

    bodies = [
      terminal(%{response("truncated") | "output" => [reasoning]}),
      terminal(%{constructed_incomplete_tool_call() | "output" => [reasoning]}),
      event("response.output_item.done", %{item: reasoning})
    ]

    log =
      capture_log(fn ->
        for body <- bodies, config <- @plain, mode <- [:legacy, :events] do
          {[{:error, error}], _} = play([sse(body)], mode, config)
          refute inspect(error, limit: :infinity) =~ sentinel
        end
      end)

    refute log =~ sentinel
  end

  defp events_in(name) do
    for "data: " <> data <- String.split(read(name <> ".sse"), "\n"), do: Jason.decode!(data)
  end

  defp terminal_response(name), do: List.last(events_in(name))["response"]
end
