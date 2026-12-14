defmodule Mojentic.LLM.Gateways.OpenAIChatCompletionsTest do
  use ExUnit.Case, async: true

  import Mox

  alias Mojentic.LLM.CompletionConfig
  alias Mojentic.LLM.Gateways.OpenAIChatCompletions
  alias Mojentic.LLM.Message

  setup :verify_on_exit!

  @schema %{"type" => "object", "properties" => %{"answer" => %{"type" => "string"}}}

  @formats [
    {nil, nil},
    {%{type: :text}, %{"type" => "text"}},
    {%{type: :json_object}, %{"type" => "json_object"}},
    {%{type: :json_object, schema: nil}, %{"type" => "json_object"}},
    {%{type: :json_object, schema: @schema},
     %{"type" => "json_schema", "json_schema" => %{"name" => "response", "schema" => @schema}}}
  ]

  @completion Jason.encode!(%{
                "model" => "gpt-4o-2024-08-06",
                "choices" => [
                  %{"message" => %{"content" => "{}"}, "finish_reason" => "stop"}
                ],
                "usage" => %{"prompt_tokens" => 7, "completion_tokens" => 2}
              })

  describe "embeddings" do
    test "weights unequal token parts before normalization" do
      text = String.duplicate(" a", 8291)

      expect(Mojentic.HTTPMock, :post, fn _url, body, _headers, _opts ->
        assert %{"input" => tokens, "model" => "text-embedding-3-large"} = Jason.decode!(body)
        assert length(tokens) == 8191
        assert Enum.uniq(tokens) == [264]
        {:ok, %{status_code: 200, body: Jason.encode!(%{data: [%{embedding: [1.0, 0.0]}]})}}
      end)

      expect(Mojentic.HTTPMock, :post, fn _url, body, _headers, _opts ->
        assert length(Jason.decode!(body)["input"]) == 100
        {:ok, %{status_code: 200, body: Jason.encode!(%{data: [%{embedding: [0.0, 1.0]}]})}}
      end)

      assert {:ok, [first, second]} = OpenAIChatCompletions.calculate_embeddings(text, nil)
      norm = :math.sqrt(8191 * 8191 + 100 * 100)
      assert_in_delta first, 8191 / norm, 1.0e-10
      assert_in_delta second, 100 / norm, 1.0e-10
    end

    test "normalizes a single part without averaging" do
      expect(Mojentic.HTTPMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status_code: 200, body: Jason.encode!(%{data: [%{embedding: [3.0, 4.0]}]})}}
      end)

      assert {:ok, [0.6, 0.8]} = OpenAIChatCompletions.calculate_embeddings("hello", nil)
    end
  end

  describe "response format forwarding" do
    test "non-streaming requests carry the configured format and omit it when absent" do
      for {format, expected} <- @formats do
        expect(Mojentic.HTTPMock, :post, fn _url, body, _headers, _opts ->
          send(self(), {:body, Jason.decode!(body)})
          {:ok, %{status_code: 200, body: @completion}}
        end)

        assert {:ok, _} =
                 OpenAIChatCompletions.complete(
                   "gpt-4o",
                   [Message.user("hi")],
                   nil,
                   config(format)
                 )

        assert_received {:body, body}
        assert_format(body, expected)
      end
    end

    test "legacy streaming requests carry the configured format and omit it when absent" do
      for {format, expected} <- @formats do
        expect_stream_body()

        "gpt-4o"
        |> OpenAIChatCompletions.complete_stream([Message.user("hi")], nil, config(format))
        |> Enum.to_list()

        assert_received {:body, body}
        assert_format(body, expected)
      end
    end

    test "single-turn event requests carry the configured format and request usage" do
      for {format, expected} <- @formats do
        expect_stream_body()

        "gpt-4o"
        |> OpenAIChatCompletions.complete_stream_events([Message.user("hi")], config(format))
        |> Enum.to_list()

        assert_received {:body, body}
        assert_format(body, expected)
        assert body["stream_options"] == %{"include_usage" => true}
      end
    end
  end

  describe "legacy streaming" do
    test "accumulates a tool call split across deltas and yields it once" do
      wire =
        Enum.map_join(
          [
            %{choices: [%{delta: %{content: "Checking"}, finish_reason: nil}]},
            %{
              choices: [
                %{
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_1",
                        function: %{name: "resolve_date", arguments: "{\"rel"}
                      }
                    ]
                  },
                  finish_reason: nil
                }
              ]
            },
            %{
              choices: [
                %{
                  delta: %{
                    tool_calls: [%{index: 0, function: %{arguments: "ative\": \"today\"}"}}]
                  },
                  finish_reason: nil
                }
              ]
            },
            %{choices: [%{delta: %{}, finish_reason: "tool_calls"}]}
          ],
          fn frame -> "data: " <> Jason.encode!(frame) <> "\n\n" end
        ) <> "data: [DONE]\n\n"

      <<first::binary-size(40), rest::binary>> = wire

      expect(Mojentic.HTTPMock, :post_stream, fn _url, _body, _headers, _opts ->
        {:ok, [{:data, first}, {:data, rest}]}
      end)

      assert [
               {:content, "Checking"},
               {:tool_calls,
                [
                  %Mojentic.LLM.ToolCall{
                    id: "call_1",
                    name: "resolve_date",
                    arguments: %{"relative" => "today"}
                  }
                ]},
               {:completed, _}
             ] =
               "gpt-4o"
               |> OpenAIChatCompletions.complete_stream([Message.user("hi")], nil, config(nil))
               |> Enum.to_list()
    end

    test "reads deltas that omit the finish_reason key" do
      wire =
        Enum.map_join(
          [
            %{choices: [%{index: 0, delta: %{content: "Checking"}}]},
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_1",
                        function: %{name: "resolve_date", arguments: "{}"}
                      }
                    ]
                  }
                }
              ]
            },
            %{choices: [%{index: 0, delta: %{}, finish_reason: "tool_calls"}]}
          ],
          fn frame -> "data: " <> Jason.encode!(frame) <> "\n\n" end
        ) <> "data: [DONE]\n\n"

      expect(Mojentic.HTTPMock, :post_stream, fn _url, _body, _headers, _opts ->
        {:ok, [{:data, wire}]}
      end)

      assert [
               {:content, "Checking"},
               {:tool_calls, [%Mojentic.LLM.ToolCall{id: "call_1", name: "resolve_date"}]},
               {:completed, _}
             ] =
               "gpt-4o"
               |> OpenAIChatCompletions.complete_stream([Message.user("hi")], nil, config(nil))
               |> Enum.to_list()
    end

    test "yields a transport failure as an error element" do
      expect(Mojentic.HTTPMock, :post_stream, fn _url, _body, _headers, _opts ->
        {:error, :econnrefused}
      end)

      assert [{:error, :econnrefused}] =
               "gpt-4o"
               |> OpenAIChatCompletions.complete_stream([Message.user("hi")], nil, config(nil))
               |> Enum.to_list()
    end
  end

  describe "response evidence" do
    test "structured responses carry reported usage, model and finish reason" do
      expect(Mojentic.HTTPMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status_code: 200, body: @completion}}
      end)

      assert {:ok, response} =
               OpenAIChatCompletions.complete_object(
                 "gpt-4o",
                 [Message.user("hi")],
                 @schema,
                 config(nil)
               )

      assert response.object == %{}
      assert response.usage == %{"prompt_tokens" => 7, "completion_tokens" => 2}
      assert response.model == "gpt-4o-2024-08-06"
      assert response.finish_reason == "stop"
    end

    test "structured responses without reported usage leave usage unknown" do
      body = Jason.encode!(%{"choices" => [%{"message" => %{"content" => "{}"}}]})

      expect(Mojentic.HTTPMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status_code: 200, body: body}}
      end)

      assert {:ok, response} =
               OpenAIChatCompletions.complete_object(
                 "gpt-4o",
                 [Message.user("hi")],
                 @schema,
                 config(nil)
               )

      assert response.usage == nil
      assert response.model == nil
      assert response.finish_reason == nil
    end
  end

  defp config(format), do: CompletionConfig.new(response_format: format)

  defp expect_stream_body do
    expect(Mojentic.HTTPMock, :post_stream, fn _url, body, _headers, _opts ->
      send(self(), {:body, Jason.decode!(body)})
      {:ok, []}
    end)
  end

  defp assert_format(body, nil), do: refute(Map.has_key?(body, "response_format"))
  defp assert_format(body, expected), do: assert(body["response_format"] == expected)
end
