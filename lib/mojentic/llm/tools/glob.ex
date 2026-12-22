defmodule Mojentic.LLM.Tools.Glob do
  @moduledoc false
  # Reads a glob pattern with the meaning that Path.wildcard/1 gives it, as data. The file
  # tools then walk the directories themselves, because Path.wildcard/1 follows every link
  # and `..`, and its matcher backtracks. The work to match a name here is at most the
  # length of the name times the length of the pattern.

  @type token :: char() | :any | :star | {:set, [Range.t()]} | {:alt, [[token()]]}

  @typedoc """
  One step of a search: go to a name, go to every directory below, or take the entries
  that match.
  """
  @type step :: {:go, String.t()} | :descend | {:match, [token()]}

  @doc "Splits a pattern into the steps of a search."
  @spec parse(String.t()) :: {:ok, [step()]} | {:error, String.t()}
  def parse(pattern) do
    segments = pattern |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))

    case parse_segments(segments, []) do
      {:ok, parsed} ->
        {literals, rest} = Enum.split_while(parsed, &literal?/1)
        {:ok, Enum.map(literals, &{:go, List.to_string(&1)}) ++ steps(rest)}

      :error ->
        {:error, "Invalid glob pattern: missing }"}
    end
  end

  defp parse_segments([], parsed), do: {:ok, Enum.reverse(parsed)}

  defp parse_segments(["**" | rest], parsed), do: parse_segments(rest, [:descend | parsed])

  defp parse_segments([segment | rest], parsed) do
    case tokens(String.to_charlist(segment), []) do
      {:ok, ~c".."} -> parse_segments(rest, parent(parsed))
      {:ok, tokens} -> parse_segments(rest, [tokens | parsed])
      :error -> :error
    end
  end

  # A `..` takes away the segment before it, as in every path that the gateway reads. A
  # pattern can thus not go up and down again to search the same directories many times.
  defp parent([segment | parsed]) when segment != ~c"..", do: parsed
  defp parent(parsed), do: [~c".." | parsed]

  defp literal?(segment), do: is_list(segment) and Enum.all?(segment, &is_integer/1)

  # A `**` that is last, or that follows another `**`, stands for any one name.
  defp steps([]), do: []
  defp steps([:descend]), do: [:descend, {:match, [:star]}]
  defp steps([:descend, :descend | rest]), do: [:descend, {:match, [:star]} | steps(rest)]
  defp steps([:descend | rest]), do: [:descend | steps(rest)]
  defp steps([tokens | rest]), do: [{:match, tokens} | steps(rest)]

  defp tokens([], parsed), do: {:ok, Enum.reverse(parsed)}

  defp tokens([?{ | rest], parsed) do
    case alternatives(rest, [], []) do
      {:ok, alternatives, rest} -> tokens(rest, [{:alt, alternatives} | parsed])
      # Braces do not nest: the outer one stands for itself.
      :nested -> tokens(rest, [?{ | parsed])
      :unclosed -> :error
    end
  end

  defp tokens(chars, parsed) do
    {token, rest} = token(chars)
    tokens(rest, token ++ parsed)
  end

  defp alternatives([], _current, _done), do: :unclosed
  defp alternatives([?{ | _rest], _current, _done), do: :nested

  defp alternatives([?, | rest], current, done),
    do: alternatives(rest, [], [Enum.reverse(current) | done])

  defp alternatives([?} | rest], current, done),
    do: {:ok, Enum.reverse(done, [Enum.reverse(current)]), rest}

  defp alternatives(chars, current, done) do
    {token, rest} = token(chars)
    alternatives(rest, token ++ current, done)
  end

  defp token([?\\]), do: {[], []}
  defp token([?\\, char | rest]), do: {[char], rest}
  defp token([?? | rest]), do: {[:any], rest}
  defp token([?* | rest]), do: {[:star], rest}

  defp token([?[ | rest]) do
    case set(rest) do
      {:ok, ranges, rest} -> {[{:set, ranges}], rest}
      :error -> {[?[], rest}
    end
  end

  defp token([char | rest]), do: {[char], rest}

  # A `]` directly after the `[` belongs to the set.
  defp set([?] | rest]), do: set(rest, [?]..?]])
  defp set(rest), do: set(rest, [])

  defp set([], _ranges), do: :error
  defp set([?] | rest], ranges), do: {:ok, ranges, rest}

  defp set([?\\, char | rest], ranges), do: set(rest, [char..char | ranges])

  defp set([low, ?-, high | rest], ranges) when low <= high,
    do: set(rest, [low..high | ranges])

  defp set([char | rest], ranges), do: set(rest, [char..char | ranges])

  @doc "Tells if tokens match a whole name."
  @spec match?([token()], String.t()) :: boolean()
  def match?(tokens, name) do
    chars = name |> String.to_charlist() |> List.to_tuple()
    tuple_size(chars) in advance(tokens, [0], chars)
  end

  # Moves over the tokens once, with every position in the name that they can reach. No
  # combination is tried twice, so there is no backtracking.
  defp advance(tokens, positions, chars) do
    Enum.reduce(tokens, positions, &reach(&1, &2, chars))
  end

  defp reach(_token, [], _chars), do: []
  defp reach(:star, positions, chars), do: Enum.to_list(Enum.min(positions)..tuple_size(chars))

  defp reach({:alt, alternatives}, positions, chars) do
    alternatives |> Enum.flat_map(&advance(&1, positions, chars)) |> Enum.uniq()
  end

  defp reach(token, positions, chars) do
    for position <- positions,
        position < tuple_size(chars),
        accepts?(token, elem(chars, position)),
        do: position + 1
  end

  defp accepts?(:any, _char), do: true
  defp accepts?({:set, ranges}, char), do: Enum.any?(ranges, &(char in &1))
  defp accepts?(token, char), do: token == char
end
