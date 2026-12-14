defmodule Mojentic.LLM.NativeItems do
  @moduledoc """
  A provider's own record of one assistant turn, kept so that it can be sent back.

  The items are opaque. They can contain encrypted reasoning that only the
  provider can read, so the fields are not for display, and `inspect/2` shows only
  the API and the number of items. Send them back unchanged and in order.

  - `api` names the API that returned the items. Only the gateway for that API
    sends them. Every other gateway uses the message's `content` and `tool_calls`.
  - `model` is the model that the request named.
  - `items` is the list that the provider returned.

  Native items take the place of `content` and `tool_calls` in the next request.
  If you edit an assistant message, set its `native_items` to `nil`.
  """

  @type t :: %__MODULE__{api: String.t(), model: String.t(), items: [map()]}

  @enforce_keys [:api, :model, :items]
  defstruct [:api, :model, :items]
end

defimpl Inspect, for: Mojentic.LLM.NativeItems do
  def inspect(native, _opts), do: "#NativeItems<#{native.api}, #{length(native.items)} item(s)>"
end
