defmodule Mojentic.LLM.Gateways.OpenAIResponsesStream do
  @moduledoc false

  # Responses API server-sent events. The stream has no `[DONE]` marker: only a
  # terminal event ends it. Tool calls and native items come from the terminal
  # event's response, because earlier events can hold incomplete items.
  #
  # `:legacy` yields the tool calls of a completed response. `:events` is the
  # single-turn API, where a function call is an error.

  @behaviour Mojentic.LLM.Gateways.TerminalEventStream

  alias Mojentic.LLM.Gateways.{OpenAIResponses, TerminalEventStream}

  def new(model, mode), do: %{buffer: "", model: model, mode: mode}

  def events(start, model, mode),
    do: TerminalEventStream.events(start, __MODULE__, new(model, mode))

  @impl TerminalEventStream
  def parse(state, chunk) do
    {lines, buffer} = lines(state.buffer, chunk)
    {Enum.flat_map(lines, &line(&1, state)), %{state | buffer: buffer}}
  end

  # An event is complete only when its line ends, so a partial line is dropped.
  @impl TerminalEventStream
  def finish(_state),
    do: {[], %{finish_reason: nil, usage: nil, provider_model: nil, metadata: nil}}

  @doc "Splits buffered text and a chunk into the complete lines and the rest."
  def lines(buffer, chunk) do
    {lines, [rest]} = (buffer <> chunk) |> String.split("\n") |> Enum.split(-1)
    {Enum.map(lines, &String.trim_trailing(&1, "\r")), rest}
  end

  @doc "Adds the semantic output in one line to the observed progress."
  def observe("data: " <> data, observed) do
    case Jason.decode(data) do
      {:ok, event} -> observe_event(event, observed)
      _ -> observed
    end
  end

  def observe(_line, observed), do: observed

  defp observe_event(
         %{"type" => "response.output_text.delta", "delta" => <<_, _::binary>>},
         seen
       ),
       do: %{seen | content: true}

  defp observe_event(
         %{"type" => "response.function_call_arguments.delta", "delta" => <<_, _::binary>>},
         seen
       ),
       do: %{seen | tool_fragments: seen.tool_fragments + 1}

  defp observe_event(%{"type" => "response.output_item.done", "item" => item}, seen) do
    if OpenAIResponses.tool_call(item) == :error,
      do: seen,
      else: %{seen | completed_tool_calls: seen.completed_tool_calls + 1}
  end

  defp observe_event(_event, seen), do: seen

  defp line("data: " <> data, state) do
    case Jason.decode(data) do
      {:ok, %{"type" => _} = event} -> event(event, state)
      _ -> [{:error, :invalid_stream_event}]
    end
  end

  defp line(_event_name_comment_or_blank, _state), do: []

  defp event(%{"type" => "response.output_text.delta", "delta" => ""}, _state), do: []

  defp event(%{"type" => "response.output_text.delta", "delta" => text}, _state)
       when is_binary(text),
       do: [{:content, text}]

  defp event(%{"type" => "response.output_text.delta"}, _state),
    do: [{:error, :invalid_stream_content}]

  defp event(
         %{"type" => "response.output_item.done", "item" => %{"type" => "function_call"}},
         %{mode: :events}
       ),
       do: [{:error, :unexpected_tool_calls}]

  defp event(%{"type" => type, "response" => response}, state)
       when type in ["response.completed", "response.incomplete", "response.failed"] do
    case OpenAIResponses.parse(response, state.model) do
      {:ok, parsed} -> finished(parsed, state.mode)
      {:error, {:provider_error, _} = reason} -> [{:error, reason}]
      {:error, :invalid_response} -> [{:error, :invalid_stream_event}]
    end
  end

  defp event(%{"type" => "error"} = event, _state),
    do: [{:error, {:provider_error, Map.take(event, ["code", "message", "param"])}}]

  defp event(_event, _state), do: []

  defp finished(%{finish_reason: "stop"} = response, _mode), do: [completed(response)]

  defp finished(%{finish_reason: "tool_calls"} = response, :legacy),
    do: [{:tool_calls, response.tool_calls}, completed(response)]

  defp finished(%{finish_reason: "tool_calls"}, :events), do: [{:error, :unexpected_tool_calls}]

  defp finished(response, _mode), do: [{:error, {:incomplete_completion, evidence(response)}}]

  defp completed(response),
    do: {:completed, Map.put(evidence(response), :native_items, response.native_items)}

  defp evidence(response) do
    %{
      finish_reason: response.finish_reason,
      usage: response.usage,
      provider_model: response.model,
      metadata: response.metadata
    }
  end
end
