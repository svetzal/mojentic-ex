defmodule Mojentic.LLM.Gateways.OpenAIChatCompletions do
  @moduledoc """
  Gateway for OpenAI's Chat Completions API, and for servers that copy it.

  It sends completions to `/chat/completions`. It supports text generation,
  structured output, tool calls, streaming and embeddings.

  ## Configuration

      export OPENAI_API_KEY=sk-...
      export OPENAI_API_ENDPOINT=https://api.openai.com/v1  # optional
      export OPENAI_TIMEOUT=60000                           # optional, milliseconds

  ## Examples

      alias Mojentic.LLM.{Broker, Message}
      alias Mojentic.LLM.Gateways.OpenAIChatCompletions

      broker = Broker.new("gpt-4o", OpenAIChatCompletions)
      messages = [Message.user("Hello!")]
      {:ok, response} = Broker.generate(broker, messages)

  """

  @behaviour Mojentic.LLM.Gateway

  alias Mojentic.LLM.Gateway
  alias Mojentic.LLM.GatewayResponse
  alias Mojentic.LLM.Tools.Tool
  alias Mojentic.LLM.Gateways.OpenAILegacyStream
  alias Mojentic.LLM.Gateways.OpenAIMessagesAdapter
  alias Mojentic.LLM.Gateways.OpenAIModelRegistry
  alias Mojentic.LLM.Gateways.OpenAIService

  require Logger

  @impl Gateway
  def complete(model, messages, tools, config) do
    with :ok <- Mojentic.LLM.Reasoning.validate(config, messages, :openai) do
      registry = OpenAIModelRegistry.new()
      openai_messages = OpenAIMessagesAdapter.adapt_messages(messages)
      adapted_params = adapt_parameters_for_model(registry, model, config)
      capabilities = OpenAIModelRegistry.get_model_capabilities(registry, model)

      body = %{
        model: model,
        messages: openai_messages
      }

      body = body |> Map.merge(adapted_params) |> put_response_format(config.response_format)

      # Add tools if provided and supported
      body =
        if tools && tools != [] && capabilities.supports_tools do
          tool_descriptors = Enum.map(tools, &Tool.descriptor/1)
          Map.put(body, :tools, tool_descriptors)
        else
          if tools && tools != [] do
            adaptation_warning(
              config,
              "Model #{model} does not support tools, ignoring tool configuration"
            )
          end

          body
        end

      Mojentic.LLM.CompletionRequest.run(
        OpenAIService.http_client(),
        OpenAIService.url("/chat/completions"),
        Jason.encode!(body),
        OpenAIService.headers(),
        OpenAIService.timeout_options(),
        config,
        {:openai, :complete},
        fn result ->
          case result do
            {:ok, %{status_code: 200, body: response_body}} ->
              parse_response(response_body)

            {:ok, %{status_code: status, body: error_body}} ->
              Logger.error("OpenAI API error: #{status} - #{error_body}")
              {:error, {:http_error, status, error_body}}

            {:error, reason} ->
              {:error, {:request_failed, reason}}
          end
        end
      )
    end
  end

  @impl Gateway
  def complete_object(model, messages, schema, config) do
    with :ok <- Mojentic.LLM.Reasoning.validate(config, messages, :openai) do
      registry = OpenAIModelRegistry.new()
      openai_messages = OpenAIMessagesAdapter.adapt_messages(messages)
      adapted_params = adapt_parameters_for_model(registry, model, config)

      body = %{
        model: model,
        messages: openai_messages,
        response_format: %{
          type: "json_schema",
          json_schema: %{
            name: "response",
            schema: schema
          }
        }
      }

      # Add adapted parameters
      body = Map.merge(body, adapted_params)

      Mojentic.LLM.CompletionRequest.run(
        OpenAIService.http_client(),
        OpenAIService.url("/chat/completions"),
        Jason.encode!(body),
        OpenAIService.headers(),
        OpenAIService.timeout_options(),
        config,
        {:openai, :complete_object},
        fn result ->
          case result do
            {:ok, %{status_code: 200, body: response_body}} ->
              parse_object_response(response_body)

            {:ok, %{status_code: status, body: error_body}} ->
              Logger.error("OpenAI API error: #{status} - #{error_body}")
              {:error, {:http_error, status, error_body}}

            {:error, reason} ->
              {:error, {:request_failed, reason}}
          end
        end
      )
    end
  end

  @doc "Returns only exact registry capacity; performs no HTTP request or pattern inference."
  @impl Gateway
  defdelegate get_model_context_window(model), to: OpenAIService

  @impl Gateway
  defdelegate get_available_models, to: OpenAIService

  @impl Gateway
  defdelegate calculate_embeddings(text, model), to: OpenAIService

  @impl Gateway
  def complete_stream(
        model,
        messages,
        tools,
        %Mojentic.LLM.CompletionConfig{recovery: recovery} = config
      )
      when not is_nil(recovery) do
    case Mojentic.LLM.Reasoning.validate(config, messages, :openai) do
      :ok ->
        registry = OpenAIModelRegistry.new()
        capabilities = OpenAIModelRegistry.get_model_capabilities(registry, model)
        body = build_stream_request_body(model, messages, tools, config, registry, capabilities)

        Mojentic.LLM.StreamRecovery.stream(
          OpenAIService.http_client(),
          OpenAIService.url("/chat/completions"),
          Jason.encode!(body),
          OpenAIService.headers(),
          [recv_timeout: OpenAIService.timeout()],
          recovery,
          :openai,
          :legacy
        )

      {:error, reason} ->
        [{:error, reason}]
    end
  end

  def complete_stream(model, messages, tools, config) do
    case Mojentic.LLM.Reasoning.validate(config, messages, :openai) do
      :ok ->
        registry = OpenAIModelRegistry.new()
        capabilities = OpenAIModelRegistry.get_model_capabilities(registry, model)

        # Check if streaming is supported
        unless capabilities.supports_streaming do
          raise "Model #{model} does not support streaming"
        end

        body = build_stream_request_body(model, messages, tools, config, registry, capabilities)

        Mojentic.LLM.StreamTiming.wrap(:openai, fn timing ->
          OpenAILegacyStream.stream(fn ->
            initiate_stream_request(body, timing)
          end)
        end)

      {:error, reason} ->
        [{:error, reason}]
    end
  end

  @impl Gateway
  def complete_stream_events(
        model,
        messages,
        %Mojentic.LLM.CompletionConfig{recovery: recovery} = config
      )
      when not is_nil(recovery) do
    case Mojentic.LLM.Reasoning.validate(config, messages, :openai) do
      :ok ->
        tools = nil
        registry = OpenAIModelRegistry.new()
        capabilities = OpenAIModelRegistry.get_model_capabilities(registry, model)
        body = build_stream_request_body(model, messages, tools, config, registry, capabilities)
        body = Map.put(body, :stream_options, %{include_usage: true})

        Mojentic.LLM.StreamRecovery.stream(
          OpenAIService.http_client(),
          OpenAIService.url("/chat/completions"),
          Jason.encode!(body),
          OpenAIService.headers(),
          [recv_timeout: OpenAIService.timeout()],
          recovery,
          :openai,
          :events
        )

      {:error, reason} ->
        [{:error, reason}]
    end
  end

  def complete_stream_events(model, messages, config) do
    case Mojentic.LLM.Reasoning.validate(config, messages, :openai) do
      :ok ->
        registry = OpenAIModelRegistry.new()
        capabilities = OpenAIModelRegistry.get_model_capabilities(registry, model)

        body =
          build_stream_request_body(model, messages, nil, config, registry, capabilities)
          |> Map.put(:stream_options, %{include_usage: true})

        client = OpenAIService.http_client()

        Mojentic.LLM.StreamTiming.wrap(:openai, fn timing ->
          Mojentic.LLM.Gateways.OpenAIStream.events(fn ->
            client.post_stream(
              OpenAIService.url("/chat/completions"),
              Jason.encode!(body),
              OpenAIService.headers(),
              recv_timeout: OpenAIService.timeout(),
              timeout: OpenAIService.timeout(),
              stream_timing: timing
            )
          end)
        end)

      {:error, reason} ->
        [{:error, reason}]
    end
  end

  defp build_stream_request_body(model, messages, tools, config, registry, capabilities) do
    openai_messages = OpenAIMessagesAdapter.adapt_messages(messages)
    adapted_params = adapt_parameters_for_model(registry, model, config)

    body = %{
      model: model,
      messages: openai_messages,
      stream: true
    }

    body = body |> Map.merge(adapted_params) |> put_response_format(config.response_format)

    if tools && tools != [] && capabilities.supports_tools do
      tool_descriptors = Enum.map(tools, &Tool.descriptor/1)
      Map.put(body, :tools, tool_descriptors)
    else
      body
    end
  end

  defp put_response_format(body, format) do
    case OpenAIMessagesAdapter.adapt_response_format(format) do
      nil -> body
      response_format -> Map.put(body, :response_format, response_format)
    end
  end

  defp initiate_stream_request(body, timing) do
    OpenAIService.http_client().post_stream(
      OpenAIService.url("/chat/completions"),
      Jason.encode!(body),
      OpenAIService.headers(),
      [stream_timing: timing] ++ OpenAIService.timeout_options()
    )
  end

  defp adaptation_warning(config, legacy_message) do
    if config.recovery == nil do
      Logger.warning(legacy_message)
    else
      Logger.warning("OpenAI completion parameter adaptation warning")
    end
  end

  defp adapt_parameters_for_model(registry, model, config) do
    capabilities = OpenAIModelRegistry.get_model_capabilities(registry, model)

    params = %{}

    params =
      case {capabilities.model_type, config.max_tokens} do
        {_, nil} -> params
        {:reasoning, limit} -> Map.put(params, :max_completion_tokens, limit)
        {_, limit} -> Map.put(params, :max_tokens, limit)
      end

    # Handle temperature restrictions
    params =
      cond do
        is_nil(config.temperature) ->
          params

        OpenAIModelRegistry.supports_temperature?(registry, model, config.temperature) ->
          Map.put(params, :temperature, config.temperature)

        capabilities.supported_temperatures == [] ->
          # Model doesn't support temperature at all
          adaptation_warning(
            config,
            "Model #{model} does not support temperature parameter at all"
          )

          params

        true ->
          adaptation_warning(
            config,
            "Model #{model} does not support temperature #{config.temperature}, using default 1.0"
          )

          Map.put(params, :temperature, 1.0)
      end

    # Add optional sampling parameters
    params =
      if config.top_p do
        Map.put(params, :top_p, config.top_p)
      else
        params
      end

    # Add reasoning_effort for reasoning models
    params =
      if config.reasoning_effort && capabilities.model_type == :reasoning do
        Map.put(params, :reasoning_effort, Atom.to_string(config.reasoning_effort))
      else
        if config.reasoning_effort && capabilities.model_type != :reasoning do
          adaptation_warning(
            config,
            "Model #{model} is not a reasoning model, ignoring reasoning_effort parameter"
          )
        end

        params
      end

    params
  end

  defp parse_response(body) do
    case Jason.decode(body) do
      {:ok, %{"choices" => [%{"message" => message} = choice | _]} = response} ->
        content = Map.get(message, "content")

        tool_calls =
          case Map.get(message, "tool_calls") do
            nil -> []
            calls -> OpenAIMessagesAdapter.convert_tool_calls(calls)
          end

        {:ok,
         %GatewayResponse{
           content: content,
           tool_calls: tool_calls,
           model: response["model"],
           usage: response["usage"],
           finish_reason: choice["finish_reason"]
         }}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp parse_object_response(body) do
    case Jason.decode(body) do
      {:ok, %{"choices" => [%{"message" => %{"content" => content}} = choice | _]} = response} ->
        case Jason.decode(content) do
          {:ok, object} ->
            {:ok,
             %GatewayResponse{
               content: content,
               object: object,
               tool_calls: [],
               model: response["model"],
               usage: response["usage"],
               finish_reason: choice["finish_reason"]
             }}

          {:error, _} ->
            {:error, :invalid_json_object}
        end

      _ ->
        {:error, :invalid_response}
    end
  end
end
