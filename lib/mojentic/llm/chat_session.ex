defmodule Mojentic.LLM.ChatSession do
  @moduledoc """
  Manages stateful conversation sessions with an LLM.

  ChatSession maintains conversation history with automatic context window
  management based on token counts. When the context exceeds the maximum
  token limit, the oldest messages are removed (preserving the system prompt).

  ## Features

  - Automatic message history tracking
  - Token-based context window management
  - Tool support through broker integration
  - Configurable system prompt and temperature
  - Tokenizer integration for accurate token counting

  ## Examples

      alias Mojentic.LLM.{Broker, ChatSession}
      alias Mojentic.LLM.Gateways.Ollama

      broker = Broker.new("qwen3:32b", Ollama)
      session = ChatSession.new(broker)

      {:ok, response} = ChatSession.send(session, "Hello!")
      # => {:ok, "Hello! How can I help you?", updated_session}

      # Continue conversation
      {:ok, response, session} = ChatSession.send(session, "Tell me a joke")

  ## Reasoning across turns

  With `Mojentic.LLM.Gateways.OpenAI`, `preserve_reasoning: true` keeps the model's
  encrypted reasoning for later user turns:

      ChatSession.send(session, "Plan the work", preserve_reasoning: true)

  The session then keeps every message of that turn, the tool calls and tool
  results included, because the reasoning is tied to everything before it. With
  `false`, the default, the session keeps only the question and the answer.

  OpenAI discards the reasoning that follows a change in the history. This occurs
  when the session removes old messages to stay in `max_context`, and when you
  change the system prompt. The conversation continues, and the response metadata
  reports the loss under `"input_transformations"`.

  ## With Tools

      alias Mojentic.LLM.Tools.DateResolver

      session = ChatSession.new(broker, tools: [DateResolver])
      {:ok, response, session} = ChatSession.send(session, "What day is tomorrow?")

  """

  alias Mojentic.LLM.Broker
  alias Mojentic.LLM.CompletionConfig
  alias Mojentic.LLM.Gateways.TokenizerGateway
  alias Mojentic.LLM.Message

  @type t :: %__MODULE__{
          broker: Broker.t(),
          messages: [sized_message()],
          system_prompt: String.t(),
          tools: [module()] | nil,
          max_context: non_neg_integer(),
          tokenizer: Mojentic.LLM.Tokenizer.t(),
          temperature: number() | nil
        }

  @type sized_message :: %{
          message: Message.t(),
          token_length: non_neg_integer()
        }

  @enforce_keys [:broker]
  defstruct [
    :broker,
    messages: [],
    system_prompt: "You are a helpful assistant.",
    tools: nil,
    max_context: 32_768,
    tokenizer: nil,
    temperature: nil
  ]

  @doc """
  Creates a new ChatSession.

  ## Options

  - `:system_prompt` - System prompt for the conversation (default: "You are a helpful assistant.")
  - `:tools` - List of tool modules to make available to the LLM (default: nil)
  - `:max_context` - Maximum token count for context window (default: 32,768)
  - `:tokenizer` - A struct implementing `Mojentic.LLM.Tokenizer` (default: auto-created via
    the module configured in `Application.get_env(:mojentic, :default_tokenizer_mod)`,
    which defaults to `Mojentic.LLM.Gateways.TokenizerGateway`)
  - `:temperature` - Temperature for response generation (default: provider setting)

  ## Examples

      broker = Broker.new("qwen3:32b", Ollama)
      session = ChatSession.new(broker)

      # With custom options
      session = ChatSession.new(broker,
        system_prompt: "You are a coding assistant.",
        max_context: 16_384,
        temperature: 0.7
      )

      # With tools
      session = ChatSession.new(broker, tools: [MyTool])

  """
  @spec new(Broker.t(), keyword()) :: t()
  def new(broker, opts \\ []) do
    system_prompt = Keyword.get(opts, :system_prompt, "You are a helpful assistant.")
    tools = Keyword.get(opts, :tools)
    max_context = Keyword.get(opts, :max_context, 32_768)
    temperature = Keyword.get(opts, :temperature)

    tokenizer =
      case Keyword.get(opts, :tokenizer) do
        nil ->
          # Create default tokenizer via the configured module (overridable for testing)
          mod = Application.get_env(:mojentic, :default_tokenizer_mod, TokenizerGateway)
          mod.new!()

        tokenizer ->
          tokenizer
      end

    session = %__MODULE__{
      broker: broker,
      system_prompt: system_prompt,
      tools: tools,
      max_context: max_context,
      tokenizer: tokenizer,
      temperature: temperature,
      messages: []
    }

    # Insert system message
    system_message = Message.system(system_prompt)
    insert_message(session, system_message)
  end

  @doc """
  Sends a query to the LLM and returns the response.

  The query is added as a user message, the LLM generates a response,
  and the response is added as an assistant message. Both are tracked
  in the conversation history.

  ## Parameters

  - `session` - The ChatSession instance
  - `query` - The user's query text

  ## Returns

  - `{:ok, response, updated_session}` - Success with response text and updated session
  - `{:error, reason}` - Error from broker

  ## Examples

      {:ok, response, session} = ChatSession.send(session, "What is 2+2?")
      # => {:ok, "2+2 equals 4.", updated_session}

      # Continue conversation
      {:ok, response, session} = ChatSession.send(session, "And what about 3+3?")

  Per-send `temperature`, `num_ctx`, `max_tokens`, `top_p` and `top_k` are
  forwarded; temperature overrides the optional session setting. `max_context`
  only controls local history trimming.

  Pass `recovery: []` as the third argument to opt into safe completion errors; include `max_attempts`
  and an admission policy to enable bounded recovery. On failure, keep the original session returned by `new/2`
  or a prior successful send; the error does not return an updated history.

  """
  @spec send(t(), String.t(), keyword()) :: {:ok, String.t(), t()} | {:error, term()}
  def send(session, query, opts \\ []) do
    # Add user message
    session = insert_message(session, Message.user(query))

    # Generate response
    config =
      session_config(session, opts)

    # Extract just the messages (without token lengths) for broker
    messages = Enum.map(session.messages, & &1.message)

    case Broker.generate_conversation(session.broker, messages, session.tools, config) do
      {:ok, response, conversation} ->
        added = native_turn(conversation, messages, config) || [Message.assistant(response)]
        {:ok, response, insert_messages(session, added)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @type stream_handle :: {t(), pid()}

  @doc """
  Sends a query to the LLM and returns a stream of response chunks.

  Because Elixir data is immutable, streaming requires a two-phase approach:
  1. `send_stream/2` returns a stream and a handle
  2. After consuming the stream, call `finalize_stream/1` with the handle to get the updated session

  The user message is added to the session before streaming begins.
  An Agent process accumulates chunks as they flow through the stream.

  ## Parameters

  - `session` - The ChatSession instance
  - `query` - The user's query text

  ## Returns

  - `{:ok, stream, handle}` where stream is an `Enumerable.t()` of string chunks
    and handle is passed to `finalize_stream/1`

  ## Examples

      {:ok, stream, handle} = ChatSession.send_stream(session, "Tell me a story")
      stream |> Stream.each(fn
        text when is_binary(text) -> IO.write(text)
        {:thinking, _text} -> :ok
        {kind, _} when kind in [:completed, :metrics, :progress] -> :ok
        {:error, error} -> IO.inspect(error)
      end) |> Stream.run()
      session = ChatSession.finalize_stream(handle)

  """
  @spec send_stream(t(), String.t()) :: {:ok, Enumerable.t(), stream_handle()}
  def send_stream(session, query) do
    # Add user message
    session = insert_message(session, Message.user(query))

    # Create an Agent to accumulate chunks
    {:ok, agent} = Agent.start_link(fn -> [] end)

    # Generate the stream from broker
    config = %CompletionConfig{temperature: session.temperature}
    messages = Enum.map(session.messages, & &1.message)
    broker_stream = Broker.generate_stream(session.broker, messages, session.tools, config)

    # Wrap the stream to accumulate chunks
    wrapped_stream =
      broker_stream
      |> Stream.each(fn
        chunk when is_binary(chunk) -> Agent.update(agent, fn chunks -> chunks ++ [chunk] end)
        {:thinking, _text} -> :ok
        {kind, _} when kind in [:completed, :metrics, :progress] -> :ok
        {:error, error} -> Agent.update(agent, fn _ -> %{status: {:error, error}} end)
      end)

    {:ok, wrapped_stream, {session, agent}}
  end

  @doc """
  Streams with per-send completion options, including sampling and output limits.
  Explicit temperature overrides the session setting; `nil` leaves it unset.
  Recovery is opt-in; failed or halted streams cannot finalize successfully.
  """
  def send_stream(session, query, opts) do
    if opts == [] do
      send_stream(session, query)
    else
      recovery_stream(session, query, opts)
    end
  end

  defp recovery_stream(session, query, opts) do
    session = insert_message(session, Message.user(query))
    {:ok, agent} = Agent.start_link(fn -> %{chunks: [], status: :running, turn: nil} end)
    config = session_config(session, opts)
    messages = Enum.map(session.messages, & &1.message)

    stream =
      Broker.stream_conversation(session.broker, messages, session.tools, config, fn result ->
        Agent.update(agent, &%{&1 | turn: native_turn(result, messages, config)})
      end)

    wrapped =
      Stream.resource(
        fn -> &Enumerable.reduce(stream, &1, fn item, _ -> {:suspend, item} end) end,
        fn continuation ->
          case continuation.({:cont, nil}) do
            {:suspended, item, rest} ->
              Agent.update(agent, fn state ->
                case item do
                  {:error, error} -> %{state | status: {:error, error}}
                  text when is_binary(text) -> %{state | chunks: [text | state.chunks]}
                  _ -> state
                end
              end)

              {[item], rest}

            {done, _} when done in [:done, :halted] ->
              Agent.update(agent, fn
                %{status: :running} = state -> %{state | status: :completed}
                state -> state
              end)

              {:halt, continuation}
          end
        end,
        fn continuation ->
          continuation.({:halt, nil})

          Agent.update(agent, fn
            %{status: :running} = state -> %{state | status: {:error, :consumer_halted}}
            state -> state
          end)
        end
      )

    {:ok, wrapped, {session, agent}}
  end

  @doc """
  Finalizes a streaming send by recording the accumulated response in the session.

  Must be called after the stream returned by `send_stream/2` has been fully consumed.

  ## Parameters

  - `handle` - The handle returned by `send_stream/2`

  ## Returns

  The updated session with the assistant's response recorded in history.

  ## Examples

      {:ok, stream, handle} = ChatSession.send_stream(session, "Tell me a story")
      stream |> Stream.each(fn
        text when is_binary(text) -> IO.write(text)
        {:thinking, _text} -> :ok
        {:completed, _evidence} -> :ok
        {:error, error} -> IO.inspect(error)
      end) |> Stream.run()
      session = ChatSession.finalize_stream(handle)

  """
  @spec finalize_stream(stream_handle()) :: t() | {:error, term()}
  def finalize_stream({session, agent}) do
    # Get accumulated chunks and stop the agent
    chunks = Agent.get(agent, & &1)
    Agent.stop(agent)

    case chunks do
      %{status: {:error, error}} -> {:error, error}
      %{status: :running} -> {:error, :stream_not_consumed}
      %{turn: [_ | _] = turn} -> insert_messages(session, turn)
      %{chunks: chunks} -> insert_message(session, assistant(Enum.reverse(chunks)))
      chunks when is_list(chunks) -> insert_message(session, assistant(chunks))
    end
  end

  @doc """
  Returns the current message history.

  Messages are returned with their token lengths for debugging
  and monitoring context usage.

  ## Examples

      messages = ChatSession.messages(session)
      total_tokens = Enum.reduce(messages, 0, fn m, acc -> acc + m.token_length end)

  """
  @spec messages(t()) :: [sized_message()]
  def messages(session), do: session.messages

  @doc """
  Returns the total token count of all messages.

  ## Examples

      token_count = ChatSession.token_count(session)
      # => 1234

  """
  @spec token_count(t()) :: non_neg_integer()
  def token_count(session) do
    Enum.reduce(session.messages, 0, fn sized_msg, acc ->
      acc + sized_msg.token_length
    end)
  end

  # Private functions

  defp session_config(session, opts) do
    opts
    |> Keyword.take([
      :temperature,
      :num_ctx,
      :max_tokens,
      :top_p,
      :top_k,
      :recovery,
      :reasoning_effort,
      :reasoning_profile,
      :preserve_reasoning
    ])
    |> Keyword.put_new(:temperature, session.temperature)
    |> CompletionConfig.new()
  end

  defp assistant(chunks), do: Message.assistant(Enum.join(chunks))

  # The messages that this turn added, when the caller keeps reasoning and the
  # provider returned native items. Reasoning is tied to everything before it, so
  # the final message's items are of no use without the tool calls and results.
  defp native_turn(conversation, sent, %{preserve_reasoning: true}) do
    added = Enum.drop(conversation, length(sent))
    if Enum.any?(added, & &1.native_items), do: added
  end

  defp native_turn(_conversation, _sent, _config), do: nil

  defp insert_message(session, message), do: insert_messages(session, [message])

  defp insert_messages(session, added) do
    messages = session.messages ++ Enum.map(added, &build_sized_message(session.tokenizer, &1))
    total_length = Enum.reduce(messages, 0, fn msg, acc -> acc + msg.token_length end)

    # Trim if needed (keep system prompt at index 0)
    %{session | messages: trim_messages(messages, total_length, session.max_context)}
  end

  defp build_sized_message(tokenizer, message) do
    # Dispatch through the tokenizer implementation for these text messages.
    %{
      message: message,
      token_length: tokenizer.__struct__.count_tokens(tokenizer, visible_text(message))
    }
  end

  # Encrypted reasoning has no length that a local tokenizer can count.
  defp visible_text(%Message{role: :assistant, tool_calls: [_ | _] = calls} = message),
    do: Enum.join([message.content | Enum.map(calls, &(&1.name <> Jason.encode!(&1.arguments)))])

  defp visible_text(message), do: message.content || ""

  defp trim_messages(messages, total_length, max_context) when total_length <= max_context do
    messages
  end

  defp trim_messages([system_msg | rest], total_length, max_context) do
    # Remove oldest non-system messages until we're under the limit
    # Always keep the system message at index 0
    trim_recursive(rest, total_length, max_context, [system_msg])
  end

  defp trim_recursive(messages, total_length, max_context, acc)
       when total_length <= max_context do
    # A tool result whose call was removed is an error at the provider.
    Enum.reverse(acc) ++ Enum.drop_while(messages, &(&1.message.role == :tool))
  end

  defp trim_recursive([oldest | rest], total_length, max_context, acc) do
    new_total = total_length - oldest.token_length
    trim_recursive(rest, new_total, max_context, acc)
  end

  defp trim_recursive([], _total_length, _max_context, acc) do
    # All messages removed (shouldn't happen in practice)
    Enum.reverse(acc)
  end
end
