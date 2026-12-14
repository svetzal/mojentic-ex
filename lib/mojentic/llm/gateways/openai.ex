defmodule Mojentic.LLM.Gateways.OpenAI do
  @moduledoc "Default OpenAI gateway. Currently the Chat Completions API."

  @behaviour Mojentic.LLM.Gateway

  alias Mojentic.LLM.Gateway
  alias Mojentic.LLM.Gateways.OpenAIChatCompletions

  @impl Gateway
  defdelegate complete(model, messages, tools, config), to: OpenAIChatCompletions
  @impl Gateway
  defdelegate complete_object(model, messages, schema, config), to: OpenAIChatCompletions
  @impl Gateway
  defdelegate complete_stream(model, messages, tools, config), to: OpenAIChatCompletions
  @impl Gateway
  defdelegate complete_stream_events(model, messages, config), to: OpenAIChatCompletions
  @impl Gateway
  defdelegate get_available_models, to: OpenAIChatCompletions
  @impl Gateway
  defdelegate calculate_embeddings(text, model), to: OpenAIChatCompletions
  @impl Gateway
  defdelegate get_model_context_window(model), to: OpenAIChatCompletions
end
