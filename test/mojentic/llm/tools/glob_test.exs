defmodule Mojentic.LLM.Tools.GlobTest do
  use ExUnit.Case, async: true

  alias Mojentic.LLM.Tools.Glob

  defp name_matches?(pattern, name) do
    {:ok, [{:match, tokens}]} = Glob.parse(pattern)
    Glob.match?(tokens, name)
  end

  describe "match?/2" do
    for {pattern, matching, other} <- [
          {"*.txt", ["a.txt", ".txt"], ["a.txt.bak", "atxt"]},
          {"a*b*c", ["abc", "a-b-c", "abbcc"], ["ab", "abcd"]},
          {"?.ex", ["a.ex", "é.ex"], [".ex", "ab.ex"]},
          {"[a-cx].md", ["a.md", "c.md", "x.md"], ["d.md", "-.md"]},
          {"[]a]*", ["]", "a1"], ["b"]},
          {"[ab*", ["[ab", "[abc"], ["a"]},
          {"*.{ex,exs}", ["a.ex", "a.exs"], ["a.e", "a.{ex,exs}"]},
          {"{,un}do*", ["do", "undone"], ["redo"]},
          {"{a*,b}{c,?}", ["ac", "axyz", "bc", "bz"], ["b", "cc"]},
          {"{a,{b,c}}*", ["{a,b}", "{a,c}!"], ["a", "b}"]},
          {"\\**", ["*", "*a"], ["a"]},
          {"{a\\,b,c?}", ["a,b", "cd"], ["a", "b"]},
          {"***", ["", "anything"], []}
        ] do
      test "#{pattern} matches whole names" do
        for name <- unquote(matching), do: assert(name_matches?(unquote(pattern), name), name)
        for name <- unquote(other), do: refute(name_matches?(unquote(pattern), name), name)
      end
    end

    test "a pattern with many stars does not backtrack" do
      refute name_matches?(String.duplicate("*a", 100) <> "b", String.duplicate("a", 250))
      refute name_matches?(String.duplicate("{a,a}", 100) <> "b", String.duplicate("a", 250))
    end
  end

  describe "parse/1" do
    test "goes straight to the names before the first wildcard" do
      assert {:ok, [{:go, "lib"}, {:go, ".cache"}, {:match, _}]} = Glob.parse("lib/.cache/*")
      assert {:ok, [{:go, "a*b"}]} = Glob.parse("a\\*b")
    end

    test "ignores empty and current directory segments" do
      assert Glob.parse("/./lib//") == {:ok, [{:go, "lib"}]}
      assert Glob.parse("") == {:ok, []}
    end

    test "descends for a segment of two stars only" do
      assert {:ok, [:descend, {:match, ~c"a"}]} = Glob.parse("**/a")
      assert {:ok, [{:match, [:star, :star, ?a]}]} = Glob.parse("**a")
      assert Glob.parse("**") == Glob.parse("**/*")
      assert Glob.parse("**/**/a") == Glob.parse("**/*/a")
    end

    test "sees an escaped parent segment as a parent segment" do
      assert Glob.parse("\\.\\./*") == Glob.parse("../*")
    end

    test "takes away the segment before a parent segment" do
      assert Glob.parse("*/\\../a") == Glob.parse("a")
      assert Glob.parse("lib/**/x/../*.ex") == Glob.parse("lib/**/*.ex")
      assert Glob.parse("a/../../b") == {:ok, [{:go, ".."}, {:go, "b"}]}
      assert Glob.parse("../../*/..") == {:ok, [{:go, ".."}, {:go, ".."}]}
    end

    test "refuses a brace that is not closed" do
      assert {:error, "Invalid glob pattern: " <> _} = Glob.parse("*.{ex,exs")
      assert {:error, _} = Glob.parse(String.duplicate("{", 10_000))
    end
  end
end
