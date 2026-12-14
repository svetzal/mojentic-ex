# Mojentic Examples

This directory contains example scripts demonstrating various features of the Mojentic Elixir library.

## Prerequisites

Before running these examples, ensure you have:

1. **Elixir installed** (version 1.14 or later)
2. **Ollama running locally** at `http://localhost:11434`
3. **At least one model pulled**, for example:
   ```bash
   ollama pull phi4:14b
   ollama pull qwen2.5:3b
   ```

### OpenAI API key (two examples)

The `openai_responses_tools.exs` and `realtime.exs` examples call the OpenAI API.
They use tokens. Set your key before you run them:

```bash
export OPENAI_API_KEY="sk-..."
```

All other examples use Ollama and do not require an API key.

## Available Examples

### Level 1: Basic LLM Usage ✅

All Level 1 examples are complete and ready to use.

#### `simple_llm.exs`
Basic text generation with a local LLM model.

```bash
mix run examples/simple_llm.exs
```

Demonstrates:
- Creating a broker with Ollama gateway
- Sending a single user message
- Receiving and displaying a response

#### `list_models.exs`
List all available models from the Ollama gateway.

```bash
mix run examples/list_models.exs
```

Demonstrates:
- Querying available models
- Error handling for gateway connection issues

#### `openai_responses_tools.exs`
Run a tool call in two rounds on the OpenAI Responses API, first with an ordinary
call and then with a stream. Give the model as the argument.

```bash
export OPENAI_API_KEY="sk-..."
mix run examples/openai_responses_tools.exs gpt-6.2-sol
```

Demonstrates:
- Tools with a model that accepts them only on the Responses API
- Sending the model's reasoning back between tool rounds
- Reading token usage from a trace and from a stream

#### `omlx.exs`
Run one chat turn against a local [oMLX](https://github.com/jundot/omlx) server
on Apple Silicon.

```bash
export OMLX_HOST=http://localhost:8000   # default
export OMLX_API_KEY=your-omlx-key        # only when the server requires a key
mix run examples/omlx.exs
```

Demonstrates:
- Creating a broker with the oMLX gateway
- Reading the model's thinking separately from its answer
- Reporting finish reason, provider model and usage

#### `structured_output.exs`
Generate structured JSON output using a schema.

```bash
mix run examples/structured_output.exs
```

Demonstrates:
- Defining a JSON schema
- Getting structured data from the LLM
- Parsing and using the structured response

#### `tool_usage.exs`
Use tools (functions) that the LLM can call.

```bash
mix run examples/tool_usage.exs
```

Demonstrates:
- Defining and registering tools
- LLM making tool calls
- Executing tool functions
- Sending tool results back to the LLM

### Level 2: Advanced LLM Features

#### `image_analysis.exs` ✅
Analyze images using vision-capable models.

```bash
mix run examples/image_analysis.exs
```

Demonstrates:
- Multimodal messages with images
- Base64 encoding of image files
- Using vision-capable models (qwen3-vl, gemma3, llava)
- Extracting text from images

**Requirements**: Vision-capable model such as `qwen3-vl:30b`, `gemma3:27b`, or `llava:latest`

#### `streaming.exs` ✅
Stream responses chunk-by-chunk with tool calling support.

```bash
mix run examples/streaming.exs
```

Demonstrates:
- Streaming text generation in real-time
- Tool calling during streaming
- Recursive streaming after tool execution
- Using a simple Calculator tool for arithmetic

#### `streaming_simple.exs` ✅
Basic streaming without tool calling.

```bash
mix run examples/streaming_simple.exs
```

Demonstrates:
- Basic streaming text generation
- Real-time chunk processing
- Simple story generation

## Configuration

### Environment Variables

You can customize behavior using these environment variables:

- `OLLAMA_HOST` - Ollama server URL (default: `http://localhost:11434`)
- `OLLAMA_TIMEOUT` - Request timeout in milliseconds (default: `300000` = 5 minutes)
- `OMLX_HOST` - oMLX server URL, without `/v1` (default: `http://localhost:8000`)
- `OMLX_API_KEY` - oMLX bearer token (default: none)
- `OMLX_TIMEOUT` - oMLX request timeout in milliseconds (default: `60000`)
- `OMLX_MODEL` - Model for `omlx.exs` (default: the first model the server lists)

Example:
```bash
export OLLAMA_HOST=http://localhost:11434
export OLLAMA_TIMEOUT=60000
mix run examples/simple_llm.exs
```

## Troubleshooting

### "Error fetching models" or connection refused

Make sure Ollama is running:
```bash
ollama serve
```

### Model not found

Pull the model first:
```bash
ollama pull phi4:14b
```

### Timeout errors

Increase the timeout for larger models:
```bash
export OLLAMA_TIMEOUT=600000  # 10 minutes
mix run examples/simple_llm.exs
```

## Next Steps

After running these examples, check out:

- [Main README](../README.md) - Library overview and installation
- [API Documentation](../doc/index.html) - Generated with `mix docs`
- [Test Suite](../test/) - More examples in the test code

### Level 2: Advanced LLM Features (Continued)

#### `chat_session.exs`
Interactive chat session maintaining conversation history.

```bash
mix run examples/chat_session.exs
```

#### `broker_examples.exs`
Comprehensive demonstration of various broker features and configurations.

```bash
mix run examples/broker_examples.exs
```

### Level 3: Tool System Extensions

#### `file_tool.exs`
Demonstrates file operations using the FileTool.

```bash
mix run examples/file_tool.exs
```

#### `ephemeral_task_manager.exs`
Task management using the TaskManager tool.

```bash
mix run examples/ephemeral_task_manager.exs
```

### Level 4: Tracing & Observability

#### `tracer_demo.exs`
Demonstrates the event tracing system for debugging and monitoring.

```bash
mix run examples/tracer_demo.exs
```

### Level 5: Parallel Tools & Realtime Voice

#### `parallel_tools.exs`
Demonstrates serial vs. parallel tool execution using `SerialToolRunner`
and `ParallelToolRunner`. Uses a synthetic slow tool — no LLM or API key
required.

```bash
mix run examples/parallel_tools.exs
```

Demonstrates:
- `SerialToolRunner` executing calls one at a time
- `ParallelToolRunner` executing the same batch concurrently
- Output order preserved regardless of completion order
- Measured speedup from parallel dispatch

#### `realtime.exs`
End-to-end realtime voice session against the OpenAI Realtime API (text mode).

**Requirements**: `OPENAI_API_KEY` environment variable (see Prerequisites above).

```bash
export OPENAI_API_KEY="sk-..."
mix run examples/realtime.exs
```

Demonstrates:
- Opening a `RealtimeVoiceBroker` session
- Subscribing to vendor-neutral events
- Sending a text message and receiving the streamed reply
- Closing the session cleanly

See [PARITY.md](../PARITY.md) for the complete feature roadmap.
