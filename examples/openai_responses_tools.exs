# OpenAI Responses API: a tool call in two rounds
#
# The second lookup needs the result of the first, so the model calls the tool in
# two rounds and then answers. The example does this twice: first with an ordinary
# call, then with a stream. It prints the token usage of every request. When the
# model reasons, its reasoning goes back to the API in each later round, and the
# example prints a line if the API did not use it.
#
# This example calls the live API and uses tokens.
#
# Usage:
#   export OPENAI_API_KEY="sk-..."
#   mix run examples/openai_responses_tools.exs gpt-6.2-sol

alias Mojentic.LLM.{Broker, CompletionConfig, Message}
alias Mojentic.LLM.Gateways.OpenAI
alias Mojentic.LLM.Tools.Tool
alias Mojentic.Tracer.TracerSystem

defmodule LookupBalance do
  @behaviour Tool

  @impl Tool
  def run(_tool, %{"account" => account}) do
    balance = rem(account * 7919, 1000)
    IO.puts("  tool: lookup_balance(#{account}) = #{balance}")
    {:ok, balance}
  end

  @impl Tool
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "lookup_balance",
        description: "Return the balance in cents for an account number",
        parameters: %{
          type: "object",
          properties: %{account: %{type: "integer"}},
          required: ["account"]
        }
      }
    }
  end
end

defmodule Report do
  def response(%{usage: usage, finish_reason: finish_reason, metadata: metadata}) do
    reasoning = get_in(usage, ["output_tokens_details", "reasoning_tokens"])

    IO.puts(
      "  #{finish_reason}: #{usage["input_tokens"]} input, " <>
        "#{usage["output_tokens"]} output (#{reasoning} reasoning)"
    )

    if removed = metadata["input_transformations"],
      do: IO.puts("  reasoning not used: #{inspect(removed)}")
  end

  def fail(reason) do
    IO.puts("Failed: #{inspect(reason)}")
    System.halt(1)
  end
end

model =
  case System.argv() do
    [model] ->
      model

    _ ->
      IO.puts("Usage: mix run examples/openai_responses_tools.exs <model>")
      System.halt(1)
  end

{:ok, tracer} = TracerSystem.start_link()
broker = Broker.new(model, OpenAI, tracer: tracer)
config = CompletionConfig.new(max_tokens: 2000, reasoning_effort: :medium)

messages = [
  Message.user("""
  Account numbers are primes. Look up the account whose number is the third prime after
  1000. Then look up the account whose number is the next prime after that balance.
  Make one lookup at a time, and report both balances in one sentence.
  """)
]

IO.puts("Ordinary call with #{model}")

case Broker.generate(broker, messages, [LookupBalance], config) do
  {:ok, answer} ->
    for %{usage: _} = response <- TracerSystem.get_events(tracer), do: Report.response(response)
    IO.puts("  answer: #{answer}")

  {:error, reason} ->
    Report.fail(reason)
end

IO.puts("Stream with #{model}")

broker
|> Broker.generate_stream(messages, [LookupBalance], config)
|> Enum.each(fn
  text when is_binary(text) ->
    IO.write(text)

  {:completed, evidence} ->
    IO.puts("")
    Report.response(evidence)

  {:error, reason} ->
    Report.fail(reason)
end)
