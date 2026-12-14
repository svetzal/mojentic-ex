defmodule Mojentic.LLM.Gateways.OpenAIMessagesAdapter do
  @moduledoc """
  Adapter for converting LLM messages to OpenAI format.

  This module handles the conversion of universal message format to
  OpenAI's API format, including multimodal content with images.
  """

  alias Mojentic.LLM.CompletionConfig
  alias Mojentic.LLM.Message
  alias Mojentic.LLM.ToolCall

  require Logger

  @doc """
  Adapts LLM messages to OpenAI format.

  ## Parameters

    * `messages` - List of LLM messages to adapt

  ## Returns

    List of messages in OpenAI API format

  """
  @spec adapt_messages([Message.t()]) :: [map()]
  def adapt_messages(messages) do
    Enum.map(messages, &adapt_message/1)
  end

  @doc """
  Converts tool calls from OpenAI format to internal format.

  ## Parameters

    * `tool_calls` - List of tool calls in OpenAI format

  ## Returns

    List of ToolCall structs

  """
  @spec convert_tool_calls([map()]) :: [ToolCall.t()]
  def convert_tool_calls(tool_calls) do
    Enum.map(tool_calls, fn tc ->
      args = parse_arguments(tc["function"]["arguments"])

      %ToolCall{
        id: tc["id"],
        name: tc["function"]["name"],
        arguments: args
      }
    end)
  end

  @doc """
  Converts a configured response format to the OpenAI-compatible
  `response_format` request value.

  Returns `nil` when no format is configured, so the request leaves it out.

  ## Examples

      iex> OpenAIMessagesAdapter.adapt_response_format(nil)
      nil

      iex> OpenAIMessagesAdapter.adapt_response_format(%{type: :text})
      %{type: "text"}

      iex> OpenAIMessagesAdapter.adapt_response_format(%{type: :json_object, schema: nil})
      %{type: "json_object"}

      iex> OpenAIMessagesAdapter.adapt_response_format(%{type: :json_object, schema: %{"type" => "object"}})
      %{type: "json_schema", json_schema: %{name: "response", schema: %{"type" => "object"}}}

  """
  @spec adapt_response_format(CompletionConfig.response_format() | nil) :: map() | nil
  def adapt_response_format(%{type: :json_object, schema: schema}) when is_map(schema),
    do: %{type: "json_schema", json_schema: %{name: "response", schema: schema}}

  def adapt_response_format(%{type: :json_object}), do: %{type: "json_object"}
  def adapt_response_format(%{type: :text}), do: %{type: "text"}
  def adapt_response_format(nil), do: nil

  @doc """
  Converts image references to the URLs that a request sends.

  URLs and data URIs pass through. A local file becomes a data URI. A file that
  cannot be read is left out, with a warning.
  """
  @spec image_urls([String.t()]) :: [String.t()]
  def image_urls(references) do
    Enum.flat_map(references, fn reference ->
      case encode_image(reference) do
        {:ok, url} ->
          [url]

        {:error, reason} ->
          Logger.warning("Failed to encode image #{reference}: #{inspect(reason)}")
          []
      end
    end)
  end

  # Private functions

  defp adapt_message(%Message{role: :system, content: content}) do
    %{role: "system", content: content || ""}
  end

  defp adapt_message(%Message{role: :user, content: content, image_paths: image_paths})
       when is_list(image_paths) and image_paths != [] do
    content_parts = []

    # Add text content
    content_parts =
      if content && content != "" do
        [%{type: "text", text: content} | content_parts]
      else
        content_parts
      end

    images =
      for url <- image_urls(image_paths), do: %{type: "image_url", image_url: %{url: url}}

    %{role: "user", content: content_parts ++ images}
  end

  defp adapt_message(%Message{role: :user, content: content}) do
    %{role: "user", content: content || ""}
  end

  defp adapt_message(%Message{role: :assistant, content: content, tool_calls: nil}) do
    %{role: "assistant", content: content || ""}
  end

  defp adapt_message(%Message{role: :assistant, content: content, tool_calls: tool_calls}) do
    formatted_calls =
      Enum.map(tool_calls, fn tc ->
        %{
          id: tc.id || "",
          type: "function",
          function: %{
            name: tc.name,
            arguments: Jason.encode!(tc.arguments)
          }
        }
      end)

    msg = %{role: "assistant", tool_calls: formatted_calls}

    if content do
      Map.put(msg, :content, content)
    else
      msg
    end
  end

  defp adapt_message(%Message{role: :tool, content: content, tool_calls: tool_calls}) do
    # Get tool_call_id from the first tool call if available
    tool_call_id =
      case tool_calls do
        [%ToolCall{id: id} | _] when not is_nil(id) -> id
        _ -> ""
      end

    %{
      role: "tool",
      content: content || "",
      tool_call_id: tool_call_id
    }
  end

  defp encode_image(reference) do
    if String.starts_with?(String.downcase(reference), ["http://", "https://", "data:"]) do
      {:ok, reference}
    else
      encode_local_image(reference)
    end
  end

  defp encode_local_image(file_path) do
    case File.read(file_path) do
      {:ok, bytes} ->
        base64_data = Base.encode64(bytes)
        image_type = get_image_type(file_path)
        {:ok, "data:image/#{image_type};base64,#{base64_data}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_image_type(file_path) do
    ext =
      file_path
      |> Path.extname()
      |> String.downcase()
      |> String.trim_leading(".")

    case ext do
      "jpg" -> "jpeg"
      "jpeg" -> "jpeg"
      "png" -> "png"
      "gif" -> "gif"
      "webp" -> "webp"
      _ -> "jpeg"
    end
  end

  defp parse_arguments(args_string) when is_binary(args_string) do
    case Jason.decode(args_string) do
      {:ok, args} when is_map(args) -> args
      _ -> %{}
    end
  end

  defp parse_arguments(_), do: %{}
end
