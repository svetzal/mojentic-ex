defmodule Mojentic.LLM.GatewayResponse do
  @moduledoc """
  Represents a response from an LLM gateway.

  A response can contain text content, a structured object,
  and/or tool calls that the LLM wants to execute.

  `native_items` holds the provider's own record of the turn when the API needs it
  back: today, OpenAI's Responses API. Copy it to the assistant message that you
  add to the conversation. `Mojentic.LLM.Broker` does this in its tool loop.

  ## Examples

      iex> %GatewayResponse{content: "Hello!"}
      %GatewayResponse{content: "Hello!", object: nil, tool_calls: [], thinking: nil, usage: nil, model: nil, finish_reason: nil, metadata: %{}}

      iex> %GatewayResponse{object: %{"answer" => 42}}
      %GatewayResponse{content: nil, object: %{"answer" => 42}, tool_calls: [], thinking: nil, usage: nil, model: nil, finish_reason: nil, metadata: %{}}

  """

  alias Mojentic.LLM.{NativeItems, ToolCall}

  @type t :: %__MODULE__{
          content: String.t() | nil,
          object: term() | nil,
          tool_calls: [ToolCall.t()],
          thinking: String.t() | nil,
          usage: map() | nil,
          model: String.t() | nil,
          finish_reason: String.t() | nil,
          metadata: map(),
          native_items: NativeItems.t() | nil
        }

  defstruct content: nil,
            object: nil,
            tool_calls: [],
            thinking: nil,
            usage: nil,
            model: nil,
            finish_reason: nil,
            metadata: %{},
            native_items: nil
end
