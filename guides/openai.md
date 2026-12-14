# OpenAI Gateways

OpenAI has two APIs for completions, and Mojentic has one gateway module for each.

| Module | Endpoint | Use it for |
| ------ | -------- | ---------- |
| `Mojentic.LLM.Gateways.OpenAI` | `/responses` | OpenAI. This is the default choice. |
| `Mojentic.LLM.Gateways.OpenAIChatCompletions` | `/chat/completions` | Another server that has only Chat Completions. |

OpenAI's newer reasoning models accept function tools only on the Responses API.

## Select the API

```elixir
alias Mojentic.LLM.Broker
alias Mojentic.LLM.Gateways.{OpenAI, OpenAIChatCompletions}

openai = Broker.new("gpt-6.2-sol", OpenAI)
compatible = Broker.new("my-model", OpenAIChatCompletions)
```

Select `OpenAIChatCompletions` when `OPENAI_API_ENDPOINT` points to an
OpenAI-compatible server without `/responses`. The endpoint does not change which
API a module uses, and neither does the model name. A request that fails is never
sent to the other API. For oMLX, use [its own gateway](omlx.md).

Both modules read the same environment variables, and share embeddings, model
listing and context-window lookup.

| Variable | Default | Meaning |
| -------- | ------- | ------- |
| `OPENAI_API_KEY` | none | The API key |
| `OPENAI_API_ENDPOINT` | `https://api.openai.com/v1` | The base URL |
| `OPENAI_TIMEOUT` | `60000` | The timeout in milliseconds |

## What each API receives

| Configuration | Responses | Chat Completions |
| ------------- | --------- | ---------------- |
| `max_tokens` | `max_output_tokens`, which includes reasoning tokens | `max_tokens`, or `max_completion_tokens` for a registered reasoning model |
| `temperature`, `top_p` | sent | sent. A registered model with a fixed temperature gets that value |
| `reasoning_effort` | `reasoning.effort` | `reasoning_effort` |
| `preserve_reasoning` | accepted | rejected before the request |
| `top_k`, `num_ctx` | not sent | not sent |

On Responses, the gateway sends each control for every model and does not use the
[model registry](openai_model_registry.md). A model can reject a control. For
example, `gpt-6.2-sol` rejects `temperature`. The provider's HTTP 400 is then the
error.

On both APIs, `:disabled` sends the effort `none`, and `:low`, `:medium`, `:high`
and `:xhigh` send their own names. `:enabled` has no OpenAI equivalent and fails
before the request with `:unsupported_openai_reasoning_controls`.

Requests to Responses always set `store: false`. Mojentic sends `strict: false`
for each tool that does not set `strict`, and for each response schema, because
the API changes or rejects ordinary schemas when `strict` is absent.

## Reasoning between requests

A Responses answer contains the model's reasoning in encrypted form. The model can
use it in the next request only if that request repeats the answer's items,
unchanged and in order. If an item is missing, the API continues without the
reasoning, and usually does not report it.

Mojentic keeps the items in the `native_items` field of `GatewayResponse` and
`Message`:

- `Broker` always sends them back inside a tool loop. There is no setting.
- `ChatSession` keeps them across user turns when you send with
  `preserve_reasoning: true`. See [Chat Sessions](chat_sessions.md#openai-reasoning-across-turns).
- Every other gateway ignores them, and uses `content` and `tool_calls`.

If you keep the history yourself, copy the field to the assistant message:

```elixir
{:ok, response} = Broker.generate_response(broker, messages, tools)

assistant = %Message{
  role: :assistant,
  content: response.content,
  tool_calls: response.tool_calls,
  native_items: response.native_items
}
```

Native items take the place of `content` and `tool_calls` in the request. **If you
edit an assistant message, set its `native_items` to `nil`.** Otherwise the API
receives the original text.

Reasoning is tied to everything before it. If you remove or change an earlier
message, or change the system prompt, the API discards the reasoning that follows.
It also discards reasoning from another model. The answer is still successful.
When the API reports the loss, the response metadata has the reasons under
`"input_transformations"`, and the gateway logs a warning.

A `reasoning` item that has no `encrypted_content` fails before the request with
`:missing_encrypted_reasoning`.

The items are private. `inspect/2`, logs, traces and errors show none of their
content. The opt-in wire trace observer records complete requests and responses,
so it does contain them.

## Finish reasons

The Responses API has no finish reason. The gateway derives one:

| Response | `finish_reason` |
| -------- | --------------- |
| completed | `"stop"` |
| completed, with a function call | `"tool_calls"` |
| completed, with a refusal | `"refusal"`. The text is in the metadata under `"refusal"` |
| incomplete, output limit reached | `"length"` |
| incomplete, any other reason | that reason |

A failed response is `{:error, {:provider_error, error}}`. Tool calls are present
only with `"tool_calls"`, so a truncated call never runs. `Broker` returns
`{:error, {:incomplete_completion, reason}}` for a refusal or an incomplete
response.

`metadata` also holds the response's `"id"`, `"status"` and, for an incomplete
response, `"incomplete_details"`. `usage` is the provider's own object, with
`"input_tokens"` and `"output_tokens"`.

## Example

`examples/openai_responses_tools.exs` runs a tool call in two rounds, with an
ordinary call and with a stream. It uses tokens on your account.
