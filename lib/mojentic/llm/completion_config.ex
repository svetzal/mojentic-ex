defmodule Mojentic.LLM.CompletionConfig do
  @moduledoc """
  Configuration for LLM completion requests.

  Set `max_tool_iterations: :infinity` to let the tool loop run until the model
  returns a final response, the gateway fails, or its caller cancels execution.
  This removes only the iteration cutoff; provider request limits still apply.

  `recovery: []` opts ordinary and structured completions into safe errors with
  one wire attempt. Set `max_attempts` to opt into bounded resends. Local providers
  require explicit admission unless acceptance is `:no` from transport evidence.
  Eligible OpenAI failures may retry without a hook. No-hook local failures with
  ambiguous acceptance stop with `:admission_required`; this differs from a hook
  that ends without a decision (`:admission_no_decision`). See `Mojentic.LLM.Recovery`
  and RECOVERY-CONFORMANCE.md for admission, cancellation and policy options.
  Recovery limits govern resends; they never time out active generation.
  Streaming recovery covers both completion stream APIs. Add
  `trace_observer: fn event -> persist(event); :ok end` inside `recovery` to receive
  raw per-wire evidence from the Req HTTP boundary. Caller storage owns retention
  and access control; these events can contain credentials and model payloads.
  An observer exception, throw, exit or return other than `:ok` terminates the
  completion with `:capture_failed` and never authorizes another inference.
  See `Mojentic.LLM.Recovery` for capture limits.

  Invalid non-nil recovery policies return `Mojentic.LLM.CompletionError` with
  `category: :policy` and `reason: :unsupported_options` without dispatching HTTP.
  Recovery-enabled completions reject provider `"length"` termination before
  decoding structured content or executing tools. Broker and ChatSession retain
  the completion error and its cause; see `Mojentic.LLM.CompletionError`.

  `reasoning_effort` accepts `:disabled`, `:enabled`, `:low`, `:medium`, `:high`
  and `:xhigh`, with exact provider controls. `nil` leaves effort unknown.
  `reasoning_profile` selects an explicit `Mojentic.LLM.ReasoningProfile`;
  incompatible efforts or native history fail before HTTP. Model names never
  select a profile. `preserve_reasoning: true` retains completed native assistant
  reasoning across Broker tool continuations; its default is `false`. It does
  not enable thinking. oMLX also requests `preserve_thinking`; server settings
  can override that request.

  OpenAI sends `"none"` for `:disabled`, and the same name for `:low`, `:medium`,
  `:high` and `:xhigh`, whatever the model is. The provider decides what a model
  supports, and its HTTP 400 is the error. OpenAI has no plain "enabled", so
  `:enabled` fails before HTTP with `:unsupported_openai_reasoning_controls`. A
  `reasoning_profile` and `reasoning_content` history fail in the same way, and so
  does `preserve_reasoning` on Chat Completions. On the Responses API it makes
  `Mojentic.LLM.ChatSession` keep encrypted reasoning across user turns; inside a
  tool loop the broker always keeps it.

  `temperature`, `num_ctx` and `max_tokens` default to `nil`: gateways omit
  unset fields so model/server defaults apply. Explicit zero temperature is kept.
  `num_ctx` is an Ollama request setting, independent of ChatSession trimming.
  `max_tokens` is the only output limit: Ollama sends `options.num_predict`,
  OpenAI sends `max_output_tokens` on Responses, and `max_tokens` (or
  `max_completion_tokens` for registered reasoning models) on Chat Completions,
  and oMLX sends `max_tokens`. The separate `num_predict` config field is removed.
  To restore the old limits, explicitly set `temperature: 1.0`,
  `num_ctx: 32_768`, and `max_tokens: 16_384`.


  ## Examples

      iex> CompletionConfig.new()
      %CompletionConfig{temperature: nil, num_ctx: nil, max_tokens: nil, top_p: nil, top_k: nil, response_format: nil, reasoning_effort: nil, max_tool_iterations: 10}

      iex> CompletionConfig.new(temperature: 0.7, max_tokens: 1000)
      %CompletionConfig{temperature: 0.7, num_ctx: nil, max_tokens: 1000, top_p: nil, top_k: nil, response_format: nil, reasoning_effort: nil, max_tool_iterations: 10}

      iex> CompletionConfig.new(top_p: 0.9, top_k: 40)
      %CompletionConfig{temperature: nil, num_ctx: nil, max_tokens: nil, top_p: 0.9, top_k: 40, response_format: nil, reasoning_effort: nil, max_tool_iterations: 10}

  """

  @type response_format :: %{
          type: :json_object | :text,
          schema: map() | nil
        }

  @type reasoning_effort :: :disabled | :enabled | :low | :medium | :high | :xhigh

  @type t :: %__MODULE__{
          temperature: number() | nil,
          num_ctx: pos_integer() | nil,
          max_tokens: pos_integer() | nil,
          top_p: float() | nil,
          top_k: integer() | nil,
          response_format: response_format() | nil,
          reasoning_effort: reasoning_effort() | nil,
          reasoning_profile: Mojentic.LLM.ReasoningProfile.t() | nil,
          preserve_reasoning: boolean(),
          recovery: keyword() | nil,
          max_tool_iterations: non_neg_integer() | :infinity
        }

  defstruct reasoning_profile: nil,
            preserve_reasoning: false,
            recovery: nil,
            temperature: nil,
            num_ctx: nil,
            max_tokens: nil,
            top_p: nil,
            top_k: nil,
            response_format: nil,
            reasoning_effort: nil,
            max_tool_iterations: 10

  @doc """
  Creates a new configuration with optional overrides.

  ## Parameters

  - `opts`: Keyword list of options to override defaults

  ## Examples

      iex> CompletionConfig.new(temperature: 0.5)
      %CompletionConfig{temperature: 0.5, num_ctx: nil, max_tokens: nil, top_p: nil, top_k: nil, response_format: nil, reasoning_effort: nil, max_tool_iterations: 10}

      iex> CompletionConfig.new(top_p: 0.95)
      %CompletionConfig{temperature: nil, num_ctx: nil, max_tokens: nil, top_p: 0.95, top_k: nil, response_format: nil, reasoning_effort: nil, max_tool_iterations: 10}

      iex> CompletionConfig.new(response_format: %{type: :json_object, schema: nil})
      %CompletionConfig{temperature: nil, num_ctx: nil, max_tokens: nil, top_p: nil, top_k: nil, response_format: %{type: :json_object, schema: nil}, reasoning_effort: nil, max_tool_iterations: 10}

  """
  def new(opts \\ []) do
    struct(__MODULE__, opts)
  end
end
