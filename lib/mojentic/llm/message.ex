defmodule Mojentic.LLM.Message do
  @moduledoc """
  Represents a message in an LLM conversation.

  `reasoning_content` carries native assistant reasoning separately from `content`.
  Ollama serializes it as `thinking`; oMLX uses `reasoning_content`.
  OpenAI rejects it.

  `native_items` carries the items that OpenAI's Responses API returned for an
  assistant turn. That API receives them in place of `content` and `tool_calls`,
  and every other gateway ignores them. Set the field to `nil` when you edit the
  message. See `Mojentic.LLM.NativeItems`.

  Messages can have different roles (system, user, assistant, tool) and
  can contain text content, tool calls, and image references.

  ## Examples

      iex> Message.user("Hello, world!")
      %Message{role: :user, content: "Hello, world!"}

      iex> Message.system("You are a helpful assistant.")
      %Message{role: :system, content: "You are a helpful assistant."}

  """

  alias Mojentic.LLM.{NativeItems, ToolCall}

  # Native reasoning is never merged into visible content or tool results.
  @type role :: :system | :user | :assistant | :tool

  @type t :: %__MODULE__{
          role: role(),
          content: String.t() | nil,
          reasoning_content: String.t() | nil,
          tool_calls: [ToolCall.t()] | nil,
          image_paths: [String.t()] | nil,
          native_items: NativeItems.t() | nil
        }

  @enforce_keys [:role]
  defstruct [
    :role,
    :content,
    :reasoning_content,
    :tool_calls,
    :image_paths,
    :native_items
  ]

  @doc """
  Creates a user message.

  ## Examples

      iex> Message.user("Hello!")
      %Message{role: :user, content: "Hello!"}

  """
  def user(content) when is_binary(content) do
    %__MODULE__{role: :user, content: content}
  end

  @doc """
  Creates a system message.

  ## Examples

      iex> Message.system("You are helpful.")
      %Message{role: :system, content: "You are helpful."}

  """
  def system(content) when is_binary(content) do
    %__MODULE__{role: :system, content: content}
  end

  @doc """
  Creates an assistant message.

  ## Examples

      iex> Message.assistant("I understand.")
      %Message{role: :assistant, content: "I understand."}

  """
  def assistant(content) when is_binary(content) do
    %__MODULE__{role: :assistant, content: content}
  end

  @doc """
  Adds image references to a message.

  Both OpenAI gateways and the oMLX gateway accept local file paths, HTTP or HTTPS URLs,
  and data URIs. URLs and data URIs pass through unchanged; scheme matching
  is case insensitive. Local files are encoded as base64 data URIs.

  ## Examples

      iex> Message.user("Describe this image") |> Message.with_images(["/path/to/image.jpg"])
      %Message{role: :user, content: "Describe this image", image_paths: ["/path/to/image.jpg"]}

  """
  def with_images(%__MODULE__{} = message, paths) when is_list(paths) do
    %{message | image_paths: paths}
  end
end
