defmodule Mojentic.TestSupport.OpenAIResponsesFixtures do
  @moduledoc false
  # Captured Responses API exchanges, copied unchanged from the monorepo's
  # fixtures/openai_responses. Responses that the capture does not have are built
  # here, and their names start with `constructed_`.

  import ExUnit.Assertions, only: [assert_receive: 1]
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Mojentic.TestSupport.{FirstTokenContract, ScriptedTransport}

  @directory "test/fixtures/openai_responses"
  @balances %{1153 => 48_211, 857 => 90_017}

  defmodule LookupBalance do
    @moduledoc false
    @behaviour Mojentic.LLM.Tools.Tool
    defstruct [:owner, strict: nil]

    @impl true
    def run(tool, %{"account" => account}) do
      send(tool.owner, {:balance_looked_up, account})
      {:ok, Mojentic.TestSupport.OpenAIResponsesFixtures.balance(account)}
    end

    @impl true
    def descriptor do
      %{
        type: "function",
        function: %{
          name: "lookup_balance",
          description: "Return the balance in cents for an account number",
          parameters: %{
            type: "object",
            properties: %{account: %{type: "integer"}, currency: %{type: "string"}},
            required: ["account"]
          }
        }
      }
    end
  end

  def balance(account), do: Map.fetch!(@balances, account)

  def read(file), do: File.read!(Path.join(@directory, file))
  def response(name), do: Jason.decode!(read(name <> ".json"))
  def request(name), do: Jason.decode!(read(name <> ".request.json"))

  @doc "The user prompt that started a captured tool conversation."
  def prompt, do: request("tool_round_1")["input"] |> hd() |> Map.fetch!("content")

  @doc "Sends the OpenAI gateways to an in-process transport that returns `responses`."
  def start_transport(responses) do
    environment = Map.new(["OPENAI_API_KEY", "OPENAI_API_ENDPOINT"], &{&1, System.get_env(&1)})
    client = Application.fetch_env!(:mojentic, :http_client)

    on_exit(fn ->
      Application.put_env(:mojentic, :http_client, client)

      Enum.each(environment, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    server = start_supervised!({ScriptedTransport, {self(), responses}})
    assert_receive {:transport_id, port}
    Application.put_env(:mojentic, :http_client, Mojentic.HTTP.ReqClient)
    System.put_env("OPENAI_API_KEY", "key")
    System.put_env("OPENAI_API_ENDPOINT", "http://127.0.0.1:#{port}/v1")
    server
  end

  def requests(server), do: GenServer.call(server, :requests)
  def path(request), do: request |> String.split(" ", parts: 3) |> Enum.at(1)
  def raw_body(request), do: request |> String.split("\r\n\r\n", parts: 2) |> List.last()
  def body(request), do: request |> raw_body() |> Jason.decode!()
  def bodies(server), do: server |> requests() |> Enum.map(&body/1)

  def http(response, status \\ 200)
  def http(response, status) when is_map(response), do: http(Jason.encode!(response), status)

  def http(body, status) do
    "HTTP/1.1 #{status} Status\r\nContent-Type: application/json\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
  end

  @doc "A complete event stream, divided into network chunks of `size` bytes."
  def sse(body, size \\ 4096), do: open_sse(body, size) <> "0\r\n\r\n"

  @doc "An event stream whose connection stays open."
  def open_sse(body, size \\ 4096),
    do:
      FirstTokenContract.headers() <>
        Enum.map_join(pieces(body, size), &FirstTokenContract.chunk/1)

  defp pieces(body, size) when byte_size(body) <= size, do: [body]

  defp pieces(body, size) do
    <<piece::binary-size(size), rest::binary>> = body
    [piece | pieces(rest, size)]
  end

  def event(type, fields),
    do: "event: #{type}\ndata: " <> Jason.encode!(Map.put(fields, :type, type)) <> "\n\n"

  @doc "The terminal event that carries a response object."
  def terminal(response),
    do: event("response.#{response["status"]}", %{response: response})

  # Constructed from OpenAI's documentation. No capture exists.
  def constructed_refusal do
    message = %{
      "type" => "message",
      "id" => "msg_constructed",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "refusal", "refusal" => "I cannot help with that."}]
    }

    %{response("structured") | "output" => [message]}
  end

  # Constructed from OpenAI's documentation. No capture exists.
  def constructed_failure do
    Map.merge(response("truncated"), %{
      "status" => "failed",
      "incomplete_details" => nil,
      "output" => [],
      "error" => %{"code" => "server_error", "message" => "The model failed to respond."}
    })
  end

  # Constructed: the first tool round, stopped by the output limit.
  def constructed_incomplete_tool_call do
    Map.merge(response("tool_round_1"), %{
      "status" => "incomplete",
      "incomplete_details" => %{"reason" => "max_output_tokens"}
    })
  end
end
