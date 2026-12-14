defmodule Mojentic.LLM.Gateways.OpenAIResponses do
  @moduledoc false

  # The Responses API's wire format, without I/O: request bodies from messages
  # and configuration, and gateway responses from response objects.

  alias Mojentic.LLM.{GatewayResponse, Message, NativeItems, Reasoning, ToolCall}
  alias Mojentic.LLM.Gateways.OpenAIMessagesAdapter
  alias Mojentic.LLM.Tools.Tool

  require Logger

  @api "openai_responses"
  @reported ["id", "status", "incomplete_details", "input_transformations"]

  @doc "Checks what must fail before a request is sent."
  def validate(messages, config) do
    with :ok <- Reasoning.validate(config, messages, :openai_responses) do
      validate_retained_reasoning(messages)
    end
  end

  # The API ignores such an item without a report, so the loss would be silent.
  defp validate_retained_reasoning(messages) do
    sealed? =
      for(
        %Message{role: :assistant, native_items: %NativeItems{api: @api, items: items}} <-
          messages,
        %{"type" => "reasoning"} = item <- items,
        do: item["encrypted_content"]
      )
      |> Enum.all?(&(is_binary(&1) and &1 != ""))

    if sealed?, do: :ok, else: {:error, :missing_encrypted_reasoning}
  end

  def request_body(model, messages, tools, config) do
    %{model: model, input: Enum.flat_map(messages, &input_items/1), store: false}
    |> put_set(:max_output_tokens, config.max_tokens)
    |> put_set(:temperature, config.temperature)
    |> put_set(:top_p, config.top_p)
    |> put_set(:reasoning, reasoning(config.reasoning_effort))
    |> put_set(:text, text(config.response_format))
    |> put_set(:tools, tools(tools))
  end

  defp put_set(body, _key, nil), do: body
  defp put_set(body, key, value), do: Map.put(body, key, value)

  defp reasoning(nil), do: nil
  defp reasoning(effort), do: %{effort: Reasoning.openai_effort(effort)}

  defp text(nil), do: nil
  defp text(%{type: :text}), do: %{format: %{type: "text"}}

  # Without `strict`, the API treats the schema as strict and rejects ordinary ones.
  defp text(%{type: :json_object, schema: schema}) when is_map(schema),
    do: %{format: %{type: "json_schema", name: "response", schema: schema, strict: false}}

  defp text(%{type: :json_object}), do: %{format: %{type: "json_object"}}

  defp tools(tools) when tools in [nil, []], do: nil
  defp tools(tools), do: Enum.map(tools, &tool/1)

  # Without `strict`, the API changes the schema: it makes optional parameters required.
  defp tool(tool) do
    descriptor = Tool.descriptor(tool)
    function = descriptor[:function] || descriptor["function"]
    function = Map.new(function, fn {key, value} -> {to_string(key), value} end)

    Map.merge(function, %{"type" => "function", "strict" => function["strict"] || false})
  end

  defp input_items(%Message{role: :user, image_paths: [_ | _] = paths} = message) do
    text = if text?(message), do: [%{type: "input_text", text: message.content}], else: []

    images =
      for url <- OpenAIMessagesAdapter.image_urls(paths),
          do: %{type: "input_image", image_url: url}

    [%{role: "user", content: text ++ images}]
  end

  defp input_items(%Message{role: role, content: content}) when role in [:system, :user],
    do: [%{role: to_string(role), content: content || ""}]

  defp input_items(%Message{
         role: :assistant,
         native_items: %NativeItems{api: @api, items: items}
       }),
       do: items

  defp input_items(%Message{role: :assistant} = message) do
    text = if text?(message), do: [%{role: "assistant", content: message.content}], else: []
    text ++ Enum.map(message.tool_calls || [], &function_call/1)
  end

  defp input_items(%Message{role: :tool} = message) do
    call_id = for %ToolCall{id: id} <- Enum.take(message.tool_calls || [], 1), do: id

    [
      %{
        type: "function_call_output",
        call_id: to_string(call_id),
        output: message.content || ""
      }
    ]
  end

  defp text?(%Message{content: content}), do: content not in [nil, ""]

  defp function_call(call) do
    %{
      type: "function_call",
      call_id: call.id || "",
      name: call.name,
      arguments: Jason.encode!(call.arguments)
    }
  end

  @doc """
  Converts a response object. Tool calls are returned only with the finish reason
  `"tool_calls"`, so a caller cannot run one from an unfinished response.
  """
  def parse(%{"status" => "failed"} = response, _model),
    do: {:error, {:provider_error, response["error"]}}

  def parse(%{"output" => output} = response, model) when is_list(output) do
    with {:ok, reason} <- finish_reason(response),
         {:ok, calls} <- tool_calls(reason, output) do
      warn_removed_reasoning(response["input_transformations"])

      {:ok,
       %GatewayResponse{
         content: content(messages(output)),
         tool_calls: calls,
         usage: response["usage"],
         model: response["model"],
         finish_reason: reason,
         metadata: metadata(response, reason),
         native_items: %NativeItems{api: @api, model: model, items: output}
       }}
    end
  end

  def parse(_response, _model), do: {:error, :invalid_response}

  @doc "Converts a response object, and decodes the last message of a finished one."
  def parse_object(response, model) do
    with {:ok, %{finish_reason: "stop"} = parsed} <- parse(response, model) do
      case response["output"] |> messages() |> Enum.take(-1) |> content() |> decode() do
        {:ok, object} -> {:ok, %{parsed | object: object}}
        :error -> {:error, :invalid_json_object}
      end
    end
  end

  defp decode(nil), do: :error

  defp decode(text) do
    with {:error, _} <- Jason.decode(text), do: :error
  end

  defp finish_reason(%{"status" => "completed", "output" => output}) do
    cond do
      refusals(output) != [] -> {:ok, "refusal"}
      Enum.any?(output, &function_call?/1) -> {:ok, "tool_calls"}
      true -> {:ok, "stop"}
    end
  end

  defp finish_reason(%{"status" => "incomplete", "incomplete_details" => %{"reason" => reason}})
       when is_binary(reason),
       do: {:ok, if(reason == "max_output_tokens", do: "length", else: reason)}

  defp finish_reason(_response), do: {:error, :invalid_response}

  defp tool_calls("tool_calls", output) do
    calls = output |> Enum.filter(&function_call?/1) |> Enum.map(&tool_call/1)
    if :error in calls, do: {:error, :invalid_response}, else: {:ok, calls}
  end

  defp tool_calls(_reason, _output), do: {:ok, []}

  defp function_call?(item), do: match?(%{"type" => "function_call"}, item)

  @doc "Returns the complete tool call that an item holds, or `:error`."
  def tool_call(%{"type" => "function_call", "call_id" => id, "name" => name} = item)
      when is_binary(id) and is_binary(name) do
    with arguments when is_binary(arguments) <- item["arguments"],
         {:ok, arguments} when is_map(arguments) <- Jason.decode(arguments) do
      %ToolCall{id: id, name: name, arguments: arguments}
    else
      _ -> :error
    end
  end

  def tool_call(_item), do: :error

  defp messages(output), do: Enum.filter(output, &match?(%{"type" => "message"}, &1))

  defp content([]), do: nil

  defp content(messages),
    do: for(%{"type" => "output_text", "text" => text} <- parts(messages), into: "", do: text)

  defp refusals(output),
    do: for(%{"type" => "refusal", "refusal" => text} <- parts(output), do: text)

  defp parts(items), do: for(%{"content" => parts} <- items, part <- List.wrap(parts), do: part)

  defp metadata(response, reason) do
    metadata =
      response |> Map.take(@reported) |> Map.reject(fn {_key, value} -> value in [nil, []] end)

    if reason == "refusal",
      do: Map.put(metadata, "refusal", Enum.join(refusals(response["output"]))),
      else: metadata
  end

  defp warn_removed_reasoning([_ | _] = removed) do
    Logger.warning(
      "OpenAI did not use #{length(removed)} reasoning item(s) from this request. " <>
        "The response metadata gives the reasons under input_transformations."
    )
  end

  defp warn_removed_reasoning(_none), do: :ok

  @doc "Counts the semantic output in a received response object, for recovery progress."
  def observed(%{"output" => output}) do
    output = List.wrap(output)

    %{
      content: content(messages(output)) not in [nil, ""],
      reasoning: false,
      tool_fragments: 0,
      completed_tool_calls: Enum.count(output, &(tool_call(&1) != :error))
    }
  end
end
