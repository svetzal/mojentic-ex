defmodule Mojentic.LLM.Gateways.OpenAI do
  @moduledoc """
  Gateway for OpenAI, through the Responses API.

  It sends completions to `/responses`. It supports text generation, structured
  output, tool calls, images, streaming and embeddings.

  Use `Mojentic.LLM.Gateways.OpenAIChatCompletions` for a server that has only
  `/chat/completions`. A custom `OPENAI_API_ENDPOINT` does not change which API
  this module uses, and a request that fails is never sent to the other API.

  ## Configuration

      export OPENAI_API_KEY=sk-...
      export OPENAI_API_ENDPOINT=https://api.openai.com/v1  # optional
      export OPENAI_TIMEOUT=60000                           # optional, milliseconds

  ## Examples

      alias Mojentic.LLM.{Broker, Message}
      alias Mojentic.LLM.Gateways.OpenAI

      broker = Broker.new("gpt-6.2-sol", OpenAI)
      messages = [Message.user("Hello!")]
      {:ok, response} = Broker.generate(broker, messages)

  ## Requests

  The gateway sends every control that the caller sets, for every model, and
  returns the provider's error when the model does not support one. `top_k` and
  `num_ctx` have no equivalent and are not sent. `max_tokens` becomes
  `max_output_tokens`, which includes reasoning tokens. Requests always set
  `store: false`.

  ## Reasoning

  The response's `native_items` hold its reasoning in encrypted form. `Broker`
  sends them back on each round of a tool loop. Without them the model loses its
  reasoning, and the API does not report it. See
  `Mojentic.LLM.ChatSession` for keeping them across user turns.

  When the API does not use reasoning that the request contained, the response
  metadata has the reasons under `"input_transformations"`, and the gateway logs
  a warning.

  ## Finish reasons

  The API reports a status, from which the gateway derives a finish reason:
  `"stop"`, `"tool_calls"`, `"refusal"` (the text is in the metadata under
  `"refusal"`), `"length"` when the output limit was reached, or the API's own
  reason for any other incomplete response. Tool calls are present only with
  `"tool_calls"`.
  """

  @behaviour Mojentic.LLM.Gateway

  alias Mojentic.LLM.{CompletionRequest, Gateway, StreamRecovery, StreamTiming}
  alias Mojentic.LLM.Gateways.{OpenAIResponses, OpenAIResponsesStream, OpenAIService}

  require Logger

  @impl Gateway
  def completion_api, do: "responses"

  @impl Gateway
  def complete(model, messages, tools, config),
    do: request(model, messages, tools, config, {:complete, &OpenAIResponses.parse/2})

  @impl Gateway
  def complete_object(model, messages, schema, config) do
    config = %{config | response_format: %{type: :json_object, schema: schema}}
    request(model, messages, nil, config, {:complete_object, &OpenAIResponses.parse_object/2})
  end

  @impl Gateway
  def complete_stream(model, messages, tools, config),
    do: stream(model, messages, tools, config, :legacy)

  @impl Gateway
  def complete_stream_events(model, messages, config),
    do: stream(model, messages, nil, config, :events)

  @impl Gateway
  defdelegate get_available_models, to: OpenAIService

  @impl Gateway
  defdelegate calculate_embeddings(text, model), to: OpenAIService

  @doc "Returns only exact registry capacity; performs no HTTP request."
  @impl Gateway
  defdelegate get_model_context_window(model), to: OpenAIService

  defp request(model, messages, tools, config, {operation, parse}) do
    with :ok <- OpenAIResponses.validate(messages, config) do
      CompletionRequest.run(
        OpenAIService.http_client(),
        OpenAIService.url("/responses"),
        Jason.encode!(OpenAIResponses.request_body(model, messages, tools, config)),
        OpenAIService.headers(),
        OpenAIService.timeout_options(),
        config,
        {:openai_responses, operation},
        &parse_result(&1, model, parse)
      )
    end
  end

  defp parse_result({:ok, %{status_code: 200, body: body}}, model, parse) do
    case Jason.decode(body) do
      {:ok, response} -> parse.(response, model)
      {:error, _} -> {:error, :invalid_response}
    end
  end

  # The body can repeat request content, so the log has the status only.
  defp parse_result({:ok, %{status_code: status, body: body}}, _model, _parse) do
    Logger.error("OpenAI API error: #{status}")
    {:error, {:http_error, status, body}}
  end

  defp parse_result({:error, reason}, _model, _parse), do: {:error, {:request_failed, reason}}

  defp stream(model, messages, tools, config, mode) do
    case OpenAIResponses.validate(messages, config) do
      :ok ->
        body =
          model
          |> OpenAIResponses.request_body(messages, tools, config)
          |> Map.put(:stream, true)
          |> Jason.encode!()

        open_stream(body, config.recovery, model, mode)

      {:error, reason} ->
        [{:error, reason}]
    end
  end

  defp open_stream(body, nil, model, mode) do
    StreamTiming.wrap(:openai_responses, fn timing ->
      OpenAIResponsesStream.events(
        fn ->
          OpenAIService.http_client().post_stream(
            OpenAIService.url("/responses"),
            body,
            OpenAIService.headers(),
            [stream_timing: timing] ++ OpenAIService.timeout_options()
          )
        end,
        model,
        mode
      )
    end)
  end

  defp open_stream(body, recovery, model, mode) do
    StreamRecovery.stream(
      OpenAIService.http_client(),
      OpenAIService.url("/responses"),
      body,
      OpenAIService.headers(),
      [
        recv_timeout: OpenAIService.timeout(),
        parser: {OpenAIResponsesStream, OpenAIResponsesStream.new(model, mode)}
      ],
      recovery,
      :openai_responses,
      mode
    )
  end
end
