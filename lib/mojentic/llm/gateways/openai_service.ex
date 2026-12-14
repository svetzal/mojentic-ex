defmodule Mojentic.LLM.Gateways.OpenAIService do
  @moduledoc false

  # What both OpenAI gateways share: the environment configuration, and the
  # operations that do not depend on which completion API a caller selected.

  alias Mojentic.LLM.Gateways.OpenAIModelRegistry

  @default_endpoint "https://api.openai.com/v1"
  @default_timeout 60_000

  def http_client do
    Application.get_env(:mojentic, :http_client, Mojentic.HTTP.ReqClient)
  end

  def url(path), do: (System.get_env("OPENAI_API_ENDPOINT") || @default_endpoint) <> path

  def headers, do: [{"Content-Type", "application/json"}, authorization()]

  def timeout do
    case Integer.parse(System.get_env("OPENAI_TIMEOUT") || "") do
      {timeout, _} -> timeout
      :error -> @default_timeout
    end
  end

  def timeout_options, do: [recv_timeout: timeout(), timeout: timeout()]

  def get_model_context_window(model) do
    OpenAIModelRegistry.get_model_context_window(OpenAIModelRegistry.new(), model)
  end

  def get_available_models do
    headers = [authorization()]

    case http_client().get(url("/models"), headers, timeout_options()) do
      {:ok, %{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => models}} ->
            names =
              models
              |> Enum.map(& &1["id"])
              |> Enum.sort()

            {:ok, names}

          _ ->
            {:error, :invalid_response}
        end

      {:ok, %{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  def calculate_embeddings(text, model) do
    model = model || "text-embedding-3-large"

    with {:ok, chunks} <- chunk_text(text, 8191),
         {:ok, embeddings} <- process_embedding_chunks(chunks, model) do
      {:ok, weighted_average_embeddings(embeddings)}
    end
  end

  defp authorization,
    do: {"Authorization", "Bearer #{System.get_env("OPENAI_API_KEY") || ""}"}

  defp chunk_text(text, chunk_size) do
    with {:ok, tokens} <- Tiktoken.CL100K.encode_ordinary(text) do
      {:ok, token_chunks(tokens, chunk_size)}
    end
  end

  defp token_chunks([], _chunk_size), do: [[]]
  defp token_chunks(tokens, chunk_size), do: Enum.chunk_every(tokens, chunk_size)

  defp process_embedding_chunks(chunks, model) do
    results =
      Enum.map(chunks, fn chunk ->
        body = %{model: model, input: chunk}

        case http_client().post(
               url("/embeddings"),
               Jason.encode!(body),
               headers(),
               timeout_options()
             ) do
          {:ok, %{status_code: 200, body: response_body}} ->
            case Jason.decode(response_body) do
              {:ok, %{"data" => [%{"embedding" => embedding} | _]}} ->
                {:ok, {embedding, length(chunk)}}

              _ ->
                {:error, :invalid_response}
            end

          {:ok, %{status_code: status}} ->
            {:error, {:http_error, status}}

          {:error, reason} ->
            {:error, {:request_failed, reason}}
        end
      end)

    errors = Enum.filter(results, fn r -> match?({:error, _}, r) end)

    if errors != [] do
      List.first(errors)
    else
      embeddings = Enum.map(results, fn {:ok, emb} -> emb end)
      {:ok, embeddings}
    end
  end

  defp weighted_average_embeddings([{embedding, _token_count}]) do
    # Single embedding - normalize and return
    normalize(embedding)
  end

  defp weighted_average_embeddings(embeddings) do
    weights = Enum.map(embeddings, fn {_embedding, token_count} -> token_count end)
    embeddings = Enum.map(embeddings, fn {embedding, _token_count} -> embedding end)
    total_weight = Enum.sum(weights)

    # Calculate weighted average
    dimension = length(List.first(embeddings))

    average =
      for dim_idx <- 0..(dimension - 1) do
        weighted_sum =
          Enum.zip(embeddings, weights)
          |> Enum.map(fn {emb, weight} ->
            Enum.at(emb, dim_idx, 0.0) * (weight / total_weight)
          end)
          |> Enum.sum()

        weighted_sum
      end

    normalize(average)
  end

  defp normalize(vector) do
    norm = :math.sqrt(Enum.reduce(vector, 0.0, fn x, acc -> acc + x * x end))

    if norm > 0.0 do
      Enum.map(vector, fn x -> x / norm end)
    else
      vector
    end
  end
end
