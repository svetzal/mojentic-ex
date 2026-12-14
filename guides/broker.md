# LLM Broker Guide

The `Mojentic.LLM.Broker` is the central interface for interacting with Large Language Models in Mojentic. It provides a consistent API across different LLM providers (gateways) and handles tool execution, error handling, and message management.

## Overview

The Broker acts as an intermediary between your application and LLM providers:

```text
Your App → Broker → Gateway → LLM Provider
                ↓
            Tool Execution
```

## Creating a Broker

```elixir
alias Mojentic.LLM.Broker
alias Mojentic.LLM.Gateways.Ollama

# Basic broker
broker = Broker.new("qwen3:14b", Ollama)

# With correlation ID for request tracking
broker = Broker.new("qwen3:14b", Ollama, "request-abc-123")
```

### Broker Structure

```elixir
%Broker{
  model: "qwen3:14b",          # Model identifier
  gateway: Ollama,             # Gateway module
  correlation_id: "request-123" # Optional tracking ID
}
```

## Text Generation

The primary use case is generating text responses:

```elixir
messages = [Message.user("Explain Elixir in one sentence")]

case Broker.generate(broker, messages) do
  {:ok, response} ->
    IO.puts(response)
    # "Elixir is a functional, concurrent programming language..."

  {:error, reason} ->
    Logger.error("Generation failed: #{inspect(reason)}")
end
```

### With Configuration

```elixir
config = CompletionConfig.new(
  temperature: 0.3,  # Lower = more focused
  max_tokens: 500
)

{:ok, response} = Broker.generate(broker, messages, [], config)
```

### With Tools

```elixir
tools = [DateResolver, CurrentDateTime]
{:ok, response} = Broker.generate(broker, messages, tools, config)
```

## Structured Output

Generate responses conforming to a JSON schema:

```elixir
schema = %{
  type: "object",
  properties: %{
    title: %{type: "string"},
    summary: %{type: "string"},
    keywords: %{
      type: "array",
      items: %{type: "string"}
    }
  },
  required: ["title", "summary"]
}

messages = [Message.user("Analyze: Elixir is a functional language")]

case Broker.generate_object(broker, messages, schema) do
  {:ok, analysis} ->
    IO.inspect(analysis)
    # %{
    #   "title" => "Elixir Language Analysis",
    #   "summary" => "Functional programming language...",
    #   "keywords" => ["functional", "concurrent", "BEAM"]
    # }

  {:error, :invalid_response} ->
    Logger.error("LLM didn't return valid JSON")
end
```

## Tool Execution Flow

When tools are provided, the Broker handles a recursive loop:

1. Send messages to LLM
2. If LLM requests tools:
   - Execute each tool
   - Add tool results to conversation
   - Return to step 1
3. Return final text response

```elixir
# Example: Date resolution tool usage
messages = [Message.user("What's the date next Monday?")]
tools = [DateResolver]

# The broker will:
# 1. Call LLM with the question
# 2. LLM responds with tool call request
# 3. Broker executes DateResolver.run(args)
# 4. Broker adds result to conversation
# 5. Calls LLM again with tool result
# 6. LLM responds with final answer
{:ok, response} = Broker.generate(broker, messages, tools)
```

### Tool Call Handling

The broker automatically:

- Matches tool calls to available tools
- Executes tools with provided arguments
- Handles tool errors gracefully
- Logs tool execution (info, warnings, errors)

```elixir
# Tool not found
23:10:42.490 [warning] Tool not found: unknown_tool
23:10:42.490 [error] Tool execution failed: Tool error: Tool not found: unknown_tool

# Successful tool execution
23:10:42.491 [info] Processing 1 tool call(s)
23:10:42.491 [info] Executing tool: resolve_date
```

## Message Management

The Broker accepts a list of messages representing the conversation:

```elixir
messages = [
  Message.system("You are a helpful coding assistant"),
  Message.user("How do I read a file in Elixir?"),
  Message.assistant("You can use File.read/1..."),
  Message.user("What about streaming?")
]

{:ok, response} = Broker.generate(broker, messages)
```

### Message Types

- `system/1` - Set LLM behavior and context
- `user/1` - User input
- `assistant/1` - LLM responses (for history)
- `tool_call/2` - LLM requesting tool execution
- `tool_result/3` - Tool execution results

## Error Handling

The Broker returns standardized error tuples:

```elixir
case Broker.generate(broker, messages) do
  {:ok, response} ->
    # Success

  {:error, :timeout} ->
    # Request timed out

  {:error, :invalid_response} ->
    # LLM returned invalid format

  {:error, {:http_error, 429}} ->
    # Rate limited

  {:error, {:http_error, 500}} ->
    # Server error

  {:error, {:gateway_error, message}} ->
    # Gateway-specific error

  {:error, {:tool_error, message}} ->
    # Tool execution failed
end
```

### Error Recovery

```elixir
def generate_with_retry(broker, messages, max_retries \\ 3) do
  case Broker.generate(broker, messages) do
    {:ok, response} ->
      {:ok, response}

    {:error, :timeout} when max_retries > 0 ->
      Logger.warn("Timeout, retrying...")
      Process.sleep(1000)
      generate_with_retry(broker, messages, max_retries - 1)

    error ->
      error
  end
end
```

## Correlation IDs

Track requests across your system:

```elixir
# Generate unique ID
correlation_id = UUID.uuid4()
broker = Broker.new("gpt-oss:20b", Ollama, correlation_id)

# ID flows through all operations
{:ok, response} = Broker.generate(broker, messages)

# Later, find logs/events by correlation_id
# [info] [request-abc-123] Processing tool call
# [info] [request-abc-123] Executing tool: resolve_date
```

## Configuration Options

Fine-tune LLM behavior:

```elixir
alias Mojentic.LLM.CompletionConfig

# Creative writing
config = CompletionConfig.new(temperature: 1.5, max_tokens: 2000)

# Factual responses
config = CompletionConfig.new(temperature: 0.1, max_tokens: 500)

# Long context
config = CompletionConfig.new(num_ctx: 32768)

# Constrained generation
config = CompletionConfig.new(
  temperature: 0.7,
  max_tokens: 256  # Limit response length
)
```

### Provider defaults and migrating output limits

`CompletionConfig.new()` leaves `temperature`, `num_ctx` and `max_tokens` unset.
All adapters omit them, including on tool continuations and retries. Ollama sends
an explicit `max_tokens` as `options.num_predict`; OpenAI uses `max_output_tokens`
on the Responses API, and `max_tokens` or `max_completion_tokens` on Chat
Completions; oMLX uses `max_tokens`.
`num_ctx` only affects Ollama. `top_p` is supported by all three; `top_k` is
supported by Ollama and oMLX. The OpenAI Chat Completions gateway still
adapts an explicit unsupported temperature to 1.0 for a registered model. See the
[OpenAI guide](openai.md) for both OpenAI gateways.

Replace `CompletionConfig.new(num_predict: n)` with
`CompletionConfig.new(max_tokens: n)`. To restore the previous defaults:

```elixir
config = CompletionConfig.new(temperature: 1.0, num_ctx: 32_768, max_tokens: 16_384)
```

When reading optional configuration fields, guard numeric operations and
comparisons with `is_number/1` or `is_integer/1`; `nil > 0` is true under Erlang
term ordering.

Without these explicit settings, Ollama uses model/server settings (possibly a
smaller context or unlimited output). OpenAI output is limited by the model,
which can increase generation length and cost. oMLX also uses server defaults.

### Reasoning Effort

You can control how much a model reasons:

```elixir
config = CompletionConfig.new(
  reasoning_effort: :high  # :disabled, :enabled, :low, :medium, :high or :xhigh
)

messages = [Message.user("Think deeply about the implications of quantum computing")]
{:ok, response} = Broker.generate(broker, messages, [], config)
```

**Ollama Gateway**: When `reasoning_effort` is set, Ollama will use the `think: true` parameter to enable extended thinking. The model's reasoning trace is available in the response's `thinking` field:

```elixir
{:ok, %GatewayResponse{
  content: "After careful analysis...",
  thinking: "Let me break this down step by step..."
}} = Broker.complete(broker, messages, config)
```

**OpenAI gateways**: the effort is sent for every model, and the provider returns HTTP 400 when the model does not support it. `:disabled` sends `none`. `:enabled` has no OpenAI equivalent and fails before the request.

## Best Practices

### 1. Use System Messages

Set clear instructions:

```elixir
messages = [
  Message.system("""
  You are a helpful assistant that provides concise answers.
  Always format code examples with proper syntax highlighting.
  """),
  Message.user("How do I create a GenServer?")
]
```

### 2. Handle Tool Errors

Tools can fail:

```elixir
defmodule MyTool do
  @behaviour Mojentic.LLM.Tools.Tool

  def run(args) do
    with {:ok, value} <- validate_args(args),
         {:ok, result} <- process(value) do
      {:ok, result}
    else
      {:error, reason} -> {:error, {:tool_error, reason}}
    end
  end
end
```

### 3. Manage Context Windows

Provider-advertised capacity is available without changing completion settings:

```elixir
alias Mojentic.LLM.{CompletionConfig, Gateway}
alias Mojentic.LLM.Gateways.Ollama

case Gateway.get_model_context_window(Ollama, "qwen3:32b") do
  {:ok, nil} -> :not_advertised
  {:ok, window} ->
    config = CompletionConfig.new(num_ctx: 8192)
    Ollama.effective_context_window(window, config)
  {:error, reason} -> {:error, reason}
end
```

The optional callback returns `{:ok, %{max_context_tokens: positive_integer,
field: provider_field}}`, optionally with `model_num_ctx` for Ollama. Compatible
dispatch returns `{:ok, nil}` for custom gateways without the callback. Provider
failures remain errors, distinct from missing metadata.

Ollama's helper uses caller `config.num_ctx` before model `model_num_ctx`, clamps
either to advertised capacity, and otherwise returns the advertised upper bound.
An unknown advertised window returns `nil`, even with a caller setting. The
server's `OLLAMA_CONTEXT_LENGTH` is unknown to the client; discovery does not
query loaded-model state or mutate config. Budgeting and ChatSession's local
`max_context` trimming remain application choices. The helper neither sets
`num_ctx` nor changes subsequent completion bodies.

Long conversations need truncation:

```elixir
def keep_recent_messages(messages, max_count \\ 10) do
  messages
  |> Enum.take(-max_count)
end

messages = keep_recent_messages(conversation_history)
{:ok, response} = Broker.generate(broker, messages)
```

### 4. Use Appropriate Timeouts

Configure gateway timeouts for large models:

```elixir
# In config.exs or environment
System.put_env("OLLAMA_TIMEOUT", "600000")  # 10 minutes
```

## Advanced Usage

### Multiple Models

```elixir
# Use different models for different tasks
fast_broker = Broker.new("phi4:14b", Ollama)
smart_broker = Broker.new("gpt-oss:20b", Ollama)

# Quick classification
{:ok, category} = Broker.generate(fast_broker, classify_messages)

# Deep analysis
{:ok, analysis} = Broker.generate(smart_broker, analysis_messages)
```

### Tool Composition

```elixir
# Combine multiple tools
tools = [
  DateResolver,
  CurrentDateTime,
  WeatherTool,
  CalculatorTool
]

# LLM can use any tool as needed
{:ok, response} = Broker.generate(broker, messages, tools)
```

### Schema Validation

```elixir
# Strict schemas ensure valid output
schema = %{
  type: "object",
  properties: %{
    confidence: %{type: "number", minimum: 0, maximum: 1},
    category: %{type: "string", enum: ["tech", "business", "other"]}
  },
  required: ["confidence", "category"],
  additionalProperties: false
}

case Broker.generate_object(broker, messages, schema) do
  {:ok, result} ->
    # Guaranteed to have required fields
    if result["confidence"] > 0.8 do
      process_high_confidence(result)
    end
end
```

## See Also

- [Getting Started](getting_started.html)
- [Tool Usage](tool_usage.html)
- [Structured Output](structured_output.html)
- [Gateway API](Mojentic.LLM.Gateway.html)

## Caller-owned context and native responses

Use `Broker.generate_response(broker, messages, tools, config)` to receive one native gateway response without
executing tools, extending history or making a follow-up request. Assemble the
complete message array before each call. The broker traces the supplied request
and returned response; it does not read repository guidance or apply a context policy.

The existing convenience completion method still executes tools and follows up.
Choose a serial or parallel runner according to the tools' effects. Parallel
execution does not make dependent edits safe.

Set `%CompletionConfig{max_tool_iterations: :infinity}` to disable the tool-round limit.
Existing finite defaults remain unchanged. Concurrency controls simultaneous
work; it is not a task budget or a loop detector.

The broker accepts configured runner structs and a `tool_context`. Timeout and cancelled outcomes retain call identity and notify completion observers.

Native responses preserve the fields supplied by the gateway. Missing provider
usage or termination evidence must remain unknown; configured model names and
text length are not substitutes for reported metadata.

## Provider evidence in response traces

`LLMResponseTracerEvent` has four optional evidence fields:

| Field | Source | When absent |
| ----- | ------ | ----------- |
| `usage` | gateway response usage, exactly as reported | `nil` |
| `provider_model` | model name the provider reported | `nil` |
| `finish_reason` | provider finish reason | `nil` |
| `metadata` | gateway response metadata map | `nil` or `%{}` |

The event's `model` field stays the configured request model.

The broker fills these fields for ordinary responses (`generate/4`,
`generate_response/4`), structured responses (`generate_object/4`) and
single-turn streams (`generate_stream_events/3`). For a single-turn stream, the
broker records the response when the stream reaches its terminal event, success
or failure. The content is the content received so far. `{:completed, evidence}`,
`{:error, {:incomplete_completion, evidence}}` and
`{:error, {:incomplete_stream, evidence}}` supply usage, provider model, finish
reason and provider metadata, as far as they arrived. Other failures leave them
`nil`. If the consumer stops before the terminal event, no response is traced.

Each gateway reports what its provider reports:

- OpenAI: `usage` is the response `usage` object. On Chat Completions, single-turn
  stream requests set `stream_options: %{include_usage: true}` so the provider
  reports usage. `metadata` records the API under `:api`, as `"responses"` or
  `"chat_completions"`. Traces never contain native items.
- Ollama: `usage` holds `prompt_eval_count` and `eval_count`, `finish_reason` is
  `done_reason`, and `metadata` holds the reported durations in nanoseconds. On a
  single-turn stream the durations come from the final frame.
- OpenAI streams have no provider duration fields; terminal metadata includes
  client-measured timing. Provider usage remains separate.

With recovery enabled, default Broker traces redact request and response payloads,
model, usage and provider metadata. Use the explicit wire trace observer only when
you intend to capture raw evidence and have chosen its storage policy.

Unknown stays unknown. The tracer never estimates tokens from text length or a
tokenizer.

Use a response trace to recover usage omitted by a downstream receipt projection.
A receipt and its matching response trace describe the same call: do not add them
together. Provider metadata can also distinguish whole-call totals from usage for
only the last internal model response.

## Image references

For OpenAI and oMLX, `Message.with_images/2` accepts local image file paths,
HTTP or HTTPS URLs, and data URIs. Remote references pass through unchanged,
including their original casing. Local files become base64 data URIs.

```elixir
messages = [
  Message.user("Describe this image")
  |> Message.with_images(["https://example.com/photo.png"])
]
Broker.generate(broker, messages)
```

## Opt-in completion recovery

Retry-After dates accept IMF-fixdate, RFC 850 and asctime and normalize to UTC
ISO 8601 in safe recovery metadata. The observed wall clock determines the
remaining delay and the complete RFC 850 50-year cutoff; exactly at the cutoff
retains the future century, and later timestamps select the previous century
before weekday validation. Past dates contribute zero. Recovery uses the greater
of the header minimum and jittered policy delay. Invalid or absent headers preserve the
policy delay. The delay ceiling and recovery budget can refuse the resend.
These rules also apply to structured output and session completions.

Set `CompletionConfig.new(recovery: [max_attempts: 3, budget: 60_000])` to
recover eligible non-streaming completions. The default remains disabled.
Without a hook, eligible OpenAI failures may retry. Ollama and oMLX stop with
`:admission_required` unless transport evidence establishes `acceptance: :no`,
such as connection refusal. An HTTP failure or a closed local socket does not
prove nonacceptance. `recovery: []` uses one attempt; `max_attempts` opts into
bounded resends. The same policy covers structured and both streaming APIs,
including ChatSession, subject to eligibility, cancellation, deadlines and
semantic replay restrictions.
For Ollama and oMLX, ambiguous failures require explicit admission; for example,
`admission: fn context -> admission_service.check(context) end`. The service must
return `:allow`, `:reject`, or `:pending`. Resolve pending decisions by sending
`{:recovery_admission, context.ref, :allow}` (or `:reject`) to `context.reply_to`.
Admission is an application decision, not automatic proof of termination.

If the hook finishes without a decision (including an unexpected return, raise,
throw, exit or worker death), recovery terminates with
`resend_permission: :admission_no_decision` and an `:admission_no_decision`
lifecycle event, followed by `:exhausted`. The provider failure, request and
attempt IDs, progress and history remain intact; callback payloads are excluded.
Explicit `:reject` keeps `:rejected` and `:admission_rejected`. Neither outcome
permits another wire request. A `:pending` return still waits for a later explicit
allow/reject, cancellation or deadline. No-hook remote/local policy is unchanged.

Migration: callers that treated every non-allow result as caller rejection must
handle `:admission_no_decision` separately. Hooks must return `:reject` to express
a deliberate refusal, or `:pending` when a decision will arrive asynchronously.
Returning `:cancelled` or `:deadline` from the hook is also an undecided result;
use the cancellation message or configured deadline to stop recovery that way.

Recovery resends only the current immutable completion. It retains tool results
and does not rerun tools or replenish the broker's tool-depth budget. Recovery
limits do not time out active generation. To cancel locally, configure
`cancel_ref: ref` and send `{:cancel, ref}` to the process running the completion.
See `Mojentic.LLM.Recovery` and RECOVERY-CONFORMANCE.md for policy and capability
limits. Both streaming APIs also support opt-in request recovery; see the
[streaming guide](streaming.md) for interruption, progress and tool safety.
Recovery-enabled streaming suppresses default payload tracing and exposes safe
lifecycle metadata through the recovery observer.

### Migrating typed policy and length failures

With recovery enabled, match invalid policy errors using
`%Mojentic.LLM.CompletionError{category: :policy, reason: :unsupported_options}`.
Previously their category was `:protocol`. They dispatch no HTTP request and
have zero wire attempts and empty history. `recovery: nil` disables recovery;
it is not an invalid policy.

A provider `"length"` finish now returns a non-retryable protocol completion
error from ordinary and structured gateways before interpreting truncated JSON
or executing tools. Recovery-enabled OpenAI and oMLX legacy streams also retain
the length cause instead of replacing it with `:invalid_stream_event`.
Broker and ChatSession propagate that same error. Use
`CompletionError.cause(error)` to explicitly inspect
`{:incomplete_completion, "length"}` or the event stream's
`{:incomplete_completion, %{finish_reason: "length"}}` evidence map.
Capture failures retain `:capture_failed`, without retaining sensitive callback
exception messages. These failures never grant replay permission.

```elixir
alias Mojentic.LLM.{ChatSession, CompletionError}

case ChatSession.send(session, "Explain this result", recovery: []) do
  {:ok, text, updated_session} ->
    {:ok, text, updated_session}

  {:error, %CompletionError{category: :policy} = error} ->
    {:error, CompletionError.safe_metadata(error)}

  {:error, %CompletionError{} = error} ->
    # Persist only safe metadata; cause/1 and received_evidence/1 are explicit
    # sensitive inspection APIs. The caller owns any continuation decision.
    {:error, CompletionError.safe_metadata(error)}

  {:error, reason} ->
    {:error, reason}
end
```

Successful recovery-disabled APIs retain their existing behavior, including
oMLX's ordinary length-limited gateway response. A failed recovery session
stream yields an error, and `ChatSession.finalize_stream/1` returns that error;
it cannot turn partial output into a successful assistant message.

## Native reasoning (3.0 migration)

Native reasoning is separate from visible content and tool results. A single
response from `Broker.generate_response/4` exposes `GatewayResponse.thinking`.
For manual outer-turn history, copy it to the completed assistant message's
`reasoning_content`; never construct history from an incomplete response.
OpenAI rejects `reasoning_content`. Its Responses API returns encrypted reasoning in
`native_items` instead; see the [OpenAI guide](openai.md#reasoning-between-requests).

```elixir
alias Mojentic.LLM.{CompletionConfig, ReasoningProfile}

config = CompletionConfig.new(
  reasoning_effort: :xhigh,
  reasoning_profile: ReasoningProfile.qwen3_8(),
  preserve_reasoning: true
)

{:ok, answer} = Broker.generate(broker, messages, tools, config)
```

Profiles are selected by the caller, regardless of the model name. Qwen3.8
supports exactly `:disabled`, `:low`, `:medium`, `:xhigh` and native history;
`:enabled` and `:high` are unsupported. Custom profiles specify a name,
`supported_efforts` and `supports_reasoning_history`. Unsupported controls fail
before HTTP. Leaving effort `nil` keeps it unknown and sends no effort control.

Retention defaults to off. Enabling it preserves completed assistant reasoning
alongside content and tool calls in each subsequent Broker tool request; it
does not enable thinking or change tool execution identity. Failed or cancelled
streams never execute pending tools or create a continuation. oMLX also requests
`chat_template_kwargs.preserve_thinking`; forced server settings can override it.
Ollama sends `thinking` history; oMLX sends `reasoning_content`. The OpenAI
gateways reject `:enabled`, profiles and `reasoning_content`. Chat Completions also
rejects `preserve_reasoning`. Responses accepts it, and always sends its own
reasoning back inside a tool loop.

Local legacy streams yield `{:thinking, text}` separately from visible strings
at the Broker boundary. Handle these tuples without rendering them as answers.
Structured output uses the same effort, profile and retention controls.
ChatSession accepts those options in `send/3` and `send_stream/3` for its Broker
tool rounds. Its bounded session history stores visible final answers; callers
managing outer-turn native history should use the response API above.

Run `scripts/verify-native-reasoning-contract` for the versioned offline production-Req
contract set. `ex-readiness-v1` also runs these public cases from source and a
fresh local Hex payload consumer using the same in-process transport and local
dependencies, without registry access. See `CONFORMANCE-3.0.0.md` for identities and
results. This establishes the declared library cases; it does not certify a live
server or model efficacy. Dependents verify upon published-version adoption.

Reasoning validation returns `{:error, reason}` before HTTP. An incompatible
profile effort returns `{:unsupported_reasoning_effort, profile_name, effort}`;
unsupported retention returns `{:unsupported_reasoning_history, profile_name}`.
Malformed controls/profiles return `:invalid_reasoning_controls` or
`:invalid_reasoning_profile`. OpenAI returns
`:unsupported_openai_reasoning_controls` for the controls that it does not have.
Handle these configuration errors directly; they do not dispatch an inference.
