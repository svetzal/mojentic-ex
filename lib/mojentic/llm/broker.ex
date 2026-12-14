defmodule Mojentic.LLM.Broker do
  @moduledoc """
  Main interface for LLM interactions.

  The broker manages communication with LLM providers through gateways,
  handles tool calling with automatic recursion, and provides a clean
  API for text and structured output generation.

  ## Examples

      # Create a broker with Ollama
      alias Mojentic.LLM.{Broker, Message}
      alias Mojentic.LLM.Gateways.Ollama

      broker = Broker.new("qwen3:32b", Ollama)

      # Generate a simple response
      messages = [Message.user("What is 2+2?")]
      {:ok, response} = Broker.generate(broker, messages)

      # Generate structured output
      schema = %{
        type: "object",
        properties: %{answer: %{type: "number"}},
        required: ["answer"]
      }
      {:ok, result} = Broker.generate_object(broker, messages, schema)

  ## Tool Support

  The broker automatically handles tool calls from the LLM. When the LLM
  requests a tool call, the broker will:

  1. Execute the tool with the provided arguments
  2. Add the tool result to the conversation
  3. Recursively call the LLM to generate the final response

  Example with tools:

      tools = [MyTool]
      {:ok, response} = Broker.generate(broker, messages, tools)

  """

  alias Mojentic.Error
  alias Mojentic.LLM.CompletionConfig
  alias Mojentic.LLM.Gateway
  alias Mojentic.LLM.GatewayResponse
  alias Mojentic.LLM.Message
  alias Mojentic.LLM.Tools.Runner
  alias Mojentic.LLM.Tools.SerialToolRunner
  alias Mojentic.LLM.Tools.Tool
  alias Mojentic.LLM.Tools.ToolCallExecution
  alias Mojentic.Tracer

  require Logger

  @type t :: %__MODULE__{
          model: String.t(),
          gateway: Gateway.gateway(),
          correlation_id: String.t() | nil,
          tracer: pid() | :null_tracer,
          tool_runner: module()
        }

  defstruct [
    :model,
    :gateway,
    :correlation_id,
    tracer: Tracer.null_tracer(),
    tool_runner: SerialToolRunner,
    tool_context: nil
  ]

  @doc """
  Creates a new LLM broker.

  ## Parameters

  - `model`: Model identifier (e.g., "qwen3:32b", "gpt-4")
  - `gateway`: Gateway module (e.g., `Mojentic.LLM.Gateways.Ollama`)
  - `opts`: Optional keyword list:
    - `:correlation_id` - Correlation ID for request tracking (default: auto-generated)
    - `:tracer` - Tracer system for observability (default: null_tracer)

  ## Examples

      iex> Broker.new("qwen3:32b", Mojentic.LLM.Gateways.Ollama)
      %Broker{model: "qwen3:32b", gateway: Mojentic.LLM.Gateways.Ollama, ...}

      iex> Broker.new("qwen3:32b", Mojentic.LLM.Gateways.Ollama, correlation_id: "custom-id-123")
      %Broker{model: "qwen3:32b", gateway: Mojentic.LLM.Gateways.Ollama, correlation_id: "custom-id-123"}

      iex> {:ok, tracer} = TracerSystem.start_link()
      iex> Broker.new("qwen3:32b", Mojentic.LLM.Gateways.Ollama, tracer: tracer)
      %Broker{model: "qwen3:32b", gateway: Mojentic.LLM.Gateways.Ollama, tracer: tracer}

  """
  def new(model, gateway, opts \\ []) do
    %__MODULE__{
      model: model,
      gateway: gateway,
      correlation_id: Keyword.get(opts, :correlation_id) || generate_correlation_id(),
      tracer: Keyword.get(opts, :tracer, Tracer.null_tracer()),
      tool_runner: Keyword.get(opts, :tool_runner, SerialToolRunner),
      tool_context: Keyword.get(opts, :tool_context)
    }
  end

  defp private_trace_value(nil, value, _safe), do: value
  defp private_trace_value(%CompletionConfig{recovery: nil}, value, _safe), do: value
  defp private_trace_value(_config, _value, safe), do: safe

  # Native items are private evidence. Only the wire observer records them.
  defp traceable(messages), do: Enum.map(messages, &%{&1 | native_items: nil})

  defp trace_metadata(broker, metadata) do
    case api_metadata(broker.gateway) do
      api when map_size(api) == 0 -> metadata
      api -> Map.merge(metadata || %{}, api)
    end
  end

  defp api_metadata(gateway) do
    if Code.ensure_loaded?(gateway) and function_exported?(gateway, :completion_api, 0),
      do: %{api: gateway.completion_api()},
      else: %{}
  end

  defp generate_correlation_id do
    UUID.uuid4()
  end

  @doc """
  Generates text response from the LLM.

  Handles tool calls automatically through recursion. When the LLM
  requests a tool call, the broker executes the tool and continues
  the conversation with the result.

  ## Parameters

  - `broker`: Broker instance
  - `messages`: List of conversation messages
  - `tools`: Optional list of tool modules (default: nil)
  - `config`: Optional completion configuration (default: default config)

  ## Returns

  - `{:ok, response_text}` on success
  - `{:error, reason}` on failure

  ## Examples

      broker = Broker.new("qwen3:32b", Ollama)
      messages = [Message.user("What is the capital of France?")]

      {:ok, response} = Broker.generate(broker, messages)
      # => {:ok, "The capital of France is Paris."}

      # With tools
      tools = [WeatherTool]
      messages = [Message.user("What's the weather in SF?")]
      {:ok, response} = Broker.generate(broker, messages, tools)

  """
  # Native reasoning stays separate and is retained only when explicitly enabled.
  def generate(broker, messages, tools \\ nil, config \\ nil) do
    with {:ok, text, _conversation} <-
           generate_conversation(broker, messages, tools, config || %CompletionConfig{}),
         do: {:ok, text}
  end

  @doc false
  # For ChatSession: also returns the conversation, with this turn's messages added.
  def generate_conversation(broker, messages, tools, config),
    do: do_generate(broker, messages, tools, config, config.max_tool_iterations)

  @doc "Returns one native response without executing tools or changing caller context."
  def generate_response(broker, messages, tools \\ nil, config \\ nil) do
    config = config || %CompletionConfig{}
    # Record LLM call in tracer
    tools_for_tracer = if tools, do: Enum.map(tools, &tool_descriptor/1), else: nil

    Tracer.record_llm_call(broker.tracer,
      model: private_trace_value(config, broker.model, "[redacted]"),
      messages: private_trace_value(config, traceable(messages), []),
      temperature: config.temperature,
      metadata: api_metadata(broker.gateway),
      tools: private_trace_value(config, tools_for_tracer, nil),
      source: __MODULE__,
      correlation_id: broker.correlation_id
    )

    # Measure call duration
    start_time = Mojentic.Clock.monotonic_ms()

    with {:ok, response} <-
           broker.gateway.complete(
             broker.model,
             messages,
             tools,
             config
           ) do
      call_duration_ms = Mojentic.Clock.monotonic_ms() - start_time

      # Record LLM response in tracer
      Tracer.record_llm_response(broker.tracer,
        model: private_trace_value(config, broker.model, "[redacted]"),
        usage: private_trace_value(config, response.usage, nil),
        provider_model: private_trace_value(config, response.model, nil),
        finish_reason: private_trace_value(config, response.finish_reason, nil),
        metadata: trace_metadata(broker, private_trace_value(config, response.metadata, %{})),
        content: private_trace_value(config, response.content || "", ""),
        tool_calls: private_trace_value(config, response.tool_calls, []),
        call_duration_ms: call_duration_ms,
        source: __MODULE__,
        correlation_id: broker.correlation_id
      )

      {:ok, response}
    end
  end

  defp do_generate(broker, messages, tools, config, iterations_remaining) do
    with {:ok, response} <- generate_response(broker, messages, tools, config),
         :ok <- completed_reasoning_response(response, config) do
      case response.tool_calls do
        [] ->
          finish_generation(response, messages, config)

        _tool_calls ->
          handle_tool_calls(
            broker,
            messages,
            response,
            tools,
            config,
            iterations_remaining
          )
      end
    end
  end

  # A truncated or otherwise unfinished response is an error, never a result.
  # Callers that want to resume own that policy through generate_response/4.
  defp completed_reasoning_response(%{finish_reason: reason}, %{preserve_reasoning: true})
       when reason not in [nil, "stop", "tool_calls"],
       do: {:error, {:incomplete_completion, reason}}

  defp completed_reasoning_response(_response, _config), do: :ok

  defp finish_generation(%{finish_reason: reason} = response, messages, config)
       when reason in [nil, "stop"],
       do: {:ok, response.content || "", finished(messages, response, config)}

  defp finish_generation(response, _messages, _config),
    do: {:error, {:incomplete_completion, response.finish_reason}}

  defp finished(messages, response, config),
    do: messages ++ [%{build_assistant_message(response, config) | tool_calls: nil}]

  # The calls have no results, so the message keeps the text only.
  defp unanswered(messages, response),
    do: messages ++ [Message.assistant(response.content || "")]

  @doc """
  Generates structured object response from the LLM.

  Uses JSON schema to enforce the structure of the response. The LLM
  will return a JSON object conforming to the provided schema.

  ## Parameters

  - `broker`: Broker instance
  - `messages`: List of conversation messages
  - `schema`: JSON schema for the expected response structure
  - `config`: Optional completion configuration (default: default config)

  ## Returns

  - `{:ok, parsed_object}` map conforming to schema on success
  - `{:error, reason}` on failure

  ## Examples

      broker = Broker.new("qwen3:32b", Ollama)

      schema = %{
        type: "object",
        properties: %{
          sentiment: %{type: "string"},
          confidence: %{type: "number"}
        },
        required: ["sentiment", "confidence"]
      }

      messages = [Message.user("I love this!")]
      {:ok, result} = Broker.generate_object(broker, messages, schema)
      # => {:ok, %{"sentiment" => "positive", "confidence" => 0.95}}

  """
  def generate_object(broker, messages, schema, config \\ nil) do
    config = config || %CompletionConfig{}

    # Record LLM call in tracer
    Tracer.record_llm_call(broker.tracer,
      model: private_trace_value(config, broker.model, "[redacted]"),
      messages: private_trace_value(config, traceable(messages), []),
      temperature: config.temperature,
      metadata: api_metadata(broker.gateway),
      tools: nil,
      source: __MODULE__,
      correlation_id: broker.correlation_id
    )

    # Measure call duration
    start_time = Mojentic.Clock.monotonic_ms()

    with {:ok, response} <-
           broker.gateway.complete_object(
             broker.model,
             messages,
             schema,
             config
           ) do
      call_duration_ms = Mojentic.Clock.monotonic_ms() - start_time

      # Record LLM response in tracer with object representation
      Tracer.record_llm_response(broker.tracer,
        model: private_trace_value(config, broker.model, "[redacted]"),
        usage: private_trace_value(config, response.usage, nil),
        provider_model: private_trace_value(config, response.model, nil),
        finish_reason: private_trace_value(config, response.finish_reason, nil),
        metadata: trace_metadata(broker, private_trace_value(config, response.metadata, %{})),
        content: private_trace_value(config, inspect(response.object), ""),
        tool_calls: [],
        call_duration_ms: call_duration_ms,
        source: __MODULE__,
        correlation_id: broker.correlation_id
      )

      object_result(response)
    end
  end

  defp object_result(%{object: nil, finish_reason: reason}) when reason not in [nil, "stop"],
    do: {:error, {:incomplete_completion, reason}}

  defp object_result(%{object: nil}), do: Error.invalid_response()
  defp object_result(%{object: object}), do: {:ok, object}

  @doc """
  Generates streaming text response from the LLM.

  Yields content chunks as they arrive, and handles tool calls automatically
  through recursion. Each successful logical completion also yields
  `{:completed, evidence}` with client timing in `evidence.metadata`; a tool turn
  and its continuation have separate clocks. When tool calls are detected, the broker executes them
  and recursively streams the LLM's follow-up response.

  ## Parameters

  - `broker`: Broker instance
  - `messages`: List of conversation messages
  - `tools`: Optional list of tool modules (default: nil)
  - `config`: Optional completion configuration (default: default config)

  ## Returns

  A stream that yields content strings as they arrive. Native local reasoning
  yields `{:thinking, text}` separately. With recovery or reasoning retention
  enabled, failures yield `{:error, CompletionError.t()}`.

  ## Examples

      broker = Broker.new("qwen3:32b", Ollama)
      messages = [Message.user("Tell me a story")]

      broker
      |> Broker.generate_stream(messages)
      |> Stream.each(fn
        text when is_binary(text) -> IO.write(text)
        {:thinking, _text} -> :ok
        {:completed, _evidence} -> :ok
        {:error, error} -> IO.inspect(error)
      end)
      |> Stream.run()

      # With tools
      tools = [DateTool]
      messages = [Message.user("What's the date tomorrow?")]

      broker
      |> Broker.generate_stream(messages, tools)
      |> Stream.each(fn
        text when is_binary(text) -> IO.write(text)
        {:thinking, _text} -> :ok
      end)
      |> Stream.run()

  """
  def generate_stream(broker, messages, tools \\ nil, config \\ nil) do
    stream_conversation(
      broker,
      messages,
      tools,
      config || %CompletionConfig{},
      fn _conversation -> :ok end
    )
  end

  @doc false
  # For ChatSession: calls `record` with the conversation when the turn succeeds.
  def stream_conversation(broker, messages, tools, config, record) do
    do_generate_stream(
      %{
        broker: recovery_stream_broker(broker, config),
        messages: messages,
        tools: tools,
        config: config,
        record: record
      },
      config.max_tool_iterations
    )
  end

  defp recovery_stream_broker(broker, %{recovery: nil}), do: broker
  defp recovery_stream_broker(broker, _config), do: %{broker | tracer: :null_tracer}

  defp do_generate_stream(turn, iterations_remaining) do
    Stream.resource(
      fn -> initialize_stream(turn, iterations_remaining) end,
      fn state -> process_stream_element(state, turn) end,
      &cleanup_stream/1
    )
  end

  @doc """
  Streams one non-executing turn with explicit terminal evidence.

  Yields `{:content, text}`, then `{:completed, evidence}` on proven completion,
  or `{:error, reason}` on failure. Partial content is not a successful result.
  No tools are supplied and no recursive generation occurs. Opt-in recovery can
  resend only before semantic output, subject to admission. Gateways
  without terminal-event support return an error without making a request.
  Halting enumeration cancels the underlying stream. Recovery-enabled streaming
  suppresses default payload tracing; use the safe recovery observer for lifecycle
  metadata. With recovery disabled, the call is always traced;
  the response is traced only when the stream reaches its terminal event, so an
  early stop records the call and no response.
  """
  def generate_stream_events(broker, messages, config \\ nil) do
    config = %{(config || %CompletionConfig{}) | max_tool_iterations: 0}
    broker = recovery_stream_broker(broker, config)

    Stream.resource(
      fn -> start_event_stream(broker, messages, config) end,
      &next_event_stream/1,
      &close_event_stream/1
    )
  end

  defp start_event_stream(broker, messages, config) do
    if Code.ensure_loaded?(broker.gateway) and
         function_exported?(broker.gateway, :complete_stream_events, 3) do
      Tracer.record_llm_call(broker.tracer,
        model: broker.model,
        messages: traceable(messages),
        temperature: config.temperature,
        metadata: api_metadata(broker.gateway),
        tools: nil,
        source: __MODULE__,
        correlation_id: broker.correlation_id
      )

      stream = broker.gateway.complete_stream_events(broker.model, messages, config)

      %{
        continuation: stream_to_continuation(stream),
        broker: broker,
        started: Mojentic.Clock.monotonic_ms(),
        content: "",
        terminal: false
      }
    else
      {:error, :stream_events_unsupported}
    end
  end

  defp next_event_stream({:error, reason}), do: {[{:error, reason}], :halt}
  defp next_event_stream(:halt), do: {:halt, :halt}
  defp next_event_stream(%{terminal: true} = state), do: {:halt, state}

  defp next_event_stream(state) do
    case next_element(state.continuation) do
      {:element, {:content, text} = event, continuation} ->
        {[event], %{state | continuation: continuation, content: state.content <> text}}

      {:element, {kind, _} = event, continuation}
      when kind in [:progress, :metrics] ->
        {[event], %{state | continuation: continuation}}

      {:element, {kind, _} = event, continuation} when kind in [:completed, :error] ->
        record_stream_response(state, event)
        {[event], %{state | continuation: continuation, terminal: true}}

      :done ->
        event = {:error, {:incomplete_stream, nil}}
        record_stream_response(state, event)
        {[event], %{state | terminal: true}}
    end
  end

  defp record_stream_response(state, terminal_event) do
    broker = state.broker
    evidence = terminal_evidence(terminal_event)

    Tracer.record_llm_response(broker.tracer,
      model: broker.model,
      usage: evidence[:usage],
      provider_model: evidence[:provider_model],
      finish_reason: evidence[:finish_reason],
      metadata: trace_metadata(broker, evidence[:metadata]),
      content: state.content,
      tool_calls: [],
      call_duration_ms: Mojentic.Clock.monotonic_ms() - state.started,
      source: __MODULE__,
      correlation_id: broker.correlation_id
    )
  end

  # Completion, incomplete-completion and incomplete-stream terminals carry
  # provider evidence. Every other failure leaves usage, provider model, finish
  # reason and provider metadata unknown.
  defp terminal_evidence({:completed, evidence}), do: evidence
  defp terminal_evidence({:error, {:incomplete_completion, evidence}}), do: evidence

  defp terminal_evidence({:error, {:incomplete_stream, evidence}}) when is_map(evidence),
    do: evidence

  defp terminal_evidence({:error, %Mojentic.LLM.CompletionError{metadata: metadata}}),
    do: %{metadata: metadata}

  defp terminal_evidence({:error, {:stream_error, _, evidence}}), do: evidence
  defp terminal_evidence(_), do: %{}

  defp close_event_stream(%{continuation: continuation}), do: continuation.({:halt, nil})
  defp close_event_stream(_), do: :ok

  # Converts a stream into a continuation function that can be stepped through
  # one element at a time using Enumerable.reduce with suspension.
  # This avoids the re-initialization problem with Enum.take/Stream.drop on
  # Stream.resource-backed streams.
  defp stream_to_continuation(stream) do
    &Enumerable.reduce(stream, &1, fn element, _acc ->
      {:suspend, element}
    end)
  end

  # Steps a continuation forward by one element.
  # Returns {:element, value, next_continuation} or :done.
  defp next_element(continuation) do
    case continuation.({:cont, nil}) do
      {:suspended, element, next_cont} -> {:element, element, next_cont}
      {:done, _} -> :done
      {:halted, _} -> :done
    end
  end

  defp cleanup_stream(%{continuation: cont}) do
    cont.({:halt, nil})
    :ok
  end

  defp cleanup_stream({:recursive, cont}) when is_function(cont) do
    cont.({:halt, nil})
    :ok
  end

  defp cleanup_stream(_), do: :ok

  # `response` accumulates the turn that is streaming now.
  defp initialize_stream(turn, iterations_remaining) do
    %{broker: broker, messages: messages, tools: tools, config: config} = turn
    stream = broker.gateway.complete_stream(broker.model, messages, tools, config)

    %{
      continuation: stream_to_continuation(stream),
      response: %GatewayResponse{content: ""},
      iterations_remaining: iterations_remaining
    }
  end

  defp process_stream_element(%{continuation: cont, response: response} = state, turn) do
    case next_element(cont) do
      {:element, {:content, chunk}, next_cont} ->
        response = %{response | content: response.content <> chunk}
        {[chunk], %{state | continuation: next_cont, response: response}}

      {:element, {:completed, evidence} = event, next_cont} ->
        response = %{response | native_items: evidence[:native_items]}
        {[event], %{state | continuation: next_cont, response: response}}

      {:element, {kind, _} = event, next_cont} when kind in [:progress, :metrics] ->
        {[event], %{state | continuation: next_cont}}

      {:element, {:tool_calls, tool_calls}, next_cont} ->
        response = %{response | tool_calls: response.tool_calls ++ tool_calls}
        {[], %{state | continuation: next_cont, response: response}}

      {:element, {:thinking, text}, next_cont} ->
        response = %{response | thinking: (response.thinking || "") <> text}
        {[{:thinking, text}], %{state | continuation: next_cont, response: response}}

      {:element, {:error, reason}, next_cont} ->
        finish_stream_error(reason, next_cont, turn.config)

      :done ->
        handle_stream_end(response, turn, state.iterations_remaining)
    end
  end

  defp process_stream_element(:halt, _turn), do: {:halt, nil}

  defp process_stream_element({:recursive, cont}, _turn) do
    case next_element(cont) do
      {:element, chunk, next_cont} ->
        {[chunk], {:recursive, next_cont}}

      :done ->
        {:halt, nil}
    end
  end

  defp finish_stream_error(%Mojentic.LLM.CompletionError{} = error, next_cont, config)
       when not is_nil(config.recovery) or config.preserve_reasoning == true do
    next_cont.({:halt, nil})
    {[{:error, error}], :halt}
  end

  defp finish_stream_error({kind, _} = reason, next_cont, _config)
       when kind in [:incomplete_stream, :incomplete_completion] do
    next_cont.({:halt, nil})
    {[{:error, reason}], :halt}
  end

  defp finish_stream_error({:stream_error, _, _} = reason, next_cont, _config) do
    next_cont.({:halt, nil})
    {[{:error, reason}], :halt}
  end

  defp finish_stream_error(reason, next_cont, config)
       when config.preserve_reasoning == true or not is_nil(config.reasoning_profile) or
              config.reasoning_effort in [:disabled, :enabled, :xhigh] or
              reason in [
                :invalid_reasoning_controls,
                :invalid_reasoning_profile,
                :unsupported_openai_reasoning_controls,
                :missing_encrypted_reasoning
              ] do
    next_cont.({:halt, nil})
    {[{:error, reason}], :halt}
  end

  defp finish_stream_error(reason, _next_cont, _config) do
    Logger.error("Streaming error: #{inspect(reason)}")
    {:halt, nil}
  end

  defp handle_stream_end(%{tool_calls: []} = response, turn, _iterations) do
    turn.record.(finished(turn.messages, response, turn.config))
    {:halt, nil}
  end

  defp handle_stream_end(response, %{tools: tools} = turn, _iterations) when tools in [nil, []] do
    Logger.warning("LLM requested tool calls but no tools provided")
    turn.record.(unanswered(turn.messages, response))
    {:halt, nil}
  end

  defp handle_stream_end(_response, _turn, iterations_remaining)
       when is_integer(iterations_remaining) and iterations_remaining <= 0 do
    Logger.error("Max tool iterations exceeded in streaming path")
    {[{:error, :max_tool_iterations_exceeded}], :halt}
  end

  defp handle_stream_end(response, turn, iterations_remaining) do
    %{broker: broker, messages: messages, tools: tools, config: config} = turn
    Logger.info("Processing #{length(response.tool_calls)} tool call(s) in stream")

    messages =
      execute_and_append_tool_results(
        broker,
        response.tool_calls,
        tools,
        messages ++ [build_assistant_message(response, config)],
        config
      )

    recursive_stream =
      do_generate_stream(%{turn | messages: messages}, next_iteration(iterations_remaining))

    {[], {:recursive, stream_to_continuation(recursive_stream)}}
  end

  defp execute_and_append_tool_results(broker, tool_calls, tools, messages, config) do
    executions =
      tool_calls
      |> Enum.with_index()
      |> Enum.map(fn {tc, idx} ->
        ToolCallExecution.new(tool_call_id(tc, idx), tc.name, tc.arguments)
      end)

    outcomes =
      Runner.run_batch(
        broker.tool_runner,
        executions,
        tools,
        broker.tool_context
      )

    append_outcome_messages(broker, tool_calls, outcomes, messages, config)
  end

  # Private functions

  defp handle_tool_calls(broker, messages, response, tools, config, iterations_remaining) do
    case tools do
      tools when tools in [nil, []] ->
        Logger.warning("LLM requested tool calls but no tools provided")
        {:ok, response.content || "", unanswered(messages, response)}

      _tools when is_integer(iterations_remaining) and iterations_remaining <= 0 ->
        Logger.error("Max tool iterations exceeded")
        {:error, :max_tool_iterations_exceeded}

      tools ->
        Logger.info("Processing #{length(response.tool_calls)} tool call(s)")

        new_messages = messages ++ [build_assistant_message(response, config)]

        executions =
          response.tool_calls
          |> Enum.with_index()
          |> Enum.map(fn {tool_call, idx} ->
            id = tool_call_id(tool_call, idx)
            ToolCallExecution.new(id, tool_call.name, tool_call.arguments)
          end)

        outcomes =
          Runner.run_batch(
            broker.tool_runner,
            executions,
            tools,
            broker.tool_context
          )

        final_messages =
          append_outcome_messages(broker, response.tool_calls, outcomes, new_messages, config)

        do_generate(broker, final_messages, tools, config, next_iteration(iterations_remaining))
    end
  end

  defp next_iteration(:infinity), do: :infinity
  defp next_iteration(remaining), do: remaining - 1

  defp tool_call_id(tool_call, idx) do
    Map.get(tool_call, :id) || "call-#{idx}"
  end

  defp append_outcome_messages(broker, tool_calls, outcomes, messages, config) do
    tool_calls
    |> Enum.zip(outcomes)
    |> Enum.reduce(messages, fn {tool_call, outcome}, acc ->
      Tracer.record_tool_call(broker.tracer,
        tool_name: private_trace_value(config, tool_call.name, "[redacted]"),
        arguments: private_trace_value(config, tool_call.arguments, %{}),
        result: private_trace_value(config, outcome_result(outcome), nil),
        caller: "Broker",
        call_duration_ms: outcome.duration_ms,
        source: __MODULE__,
        correlation_id: broker.correlation_id
      )

      if outcome.ok? do
        acc ++
          [
            %Message{
              role: :tool,
              content: Jason.encode!(outcome.result),
              tool_calls: [tool_call]
            }
          ]
      else
        if config == nil or config.recovery == nil do
          Logger.error("Tool execution failed: #{Error.format_error(outcome.error)}")
        else
          Logger.error("Tool execution failed")
        end

        acc ++
          [
            %Message{
              role: :tool,
              content: Jason.encode!(%{"error" => inspect(outcome.error)}),
              tool_calls: [tool_call]
            }
          ]
      end
    end)
  end

  defp outcome_result(%{ok?: true, result: result}), do: result
  defp outcome_result(%{ok?: false, error: err}), do: {:error, err}

  defp build_assistant_message(response, config) do
    %Message{
      role: :assistant,
      content: response.content,
      tool_calls: response.tool_calls,
      reasoning_content: if(config.preserve_reasoning, do: response.thinking),
      # Not controlled by preserve_reasoning: without them, the provider loses its
      # reasoning between tool rounds and does not report it.
      native_items: response.native_items
    }
  end

  defp tool_descriptor(tool) do
    descriptor = Tool.descriptor(tool)
    function = descriptor["function"] || descriptor[:function]

    %{
      "name" => function["name"] || function[:name],
      "description" => function["description"] || function[:description]
    }
  end
end
