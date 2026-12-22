defmodule Mojentic.LLM.Tools.FileManagerTest do
  use ExUnit.Case, async: true

  alias Mojentic.LLM.Tools.FilesystemGateway
  alias Mojentic.LLM.Tools.CreateDirectoryTool
  alias Mojentic.LLM.Tools.FindFilesByGlobTool
  alias Mojentic.LLM.Tools.FindFilesContainingTool
  alias Mojentic.LLM.Tools.FindLinesMatchingTool
  alias Mojentic.LLM.Tools.ListAllFilesTool
  alias Mojentic.LLM.Tools.ListFilesTool
  alias Mojentic.LLM.Tools.ReadFileTool
  alias Mojentic.LLM.Tools.WriteFileTool

  setup do
    # Create a temporary directory for testing
    base_path = System.tmp_dir!() |> Path.join("mojentic_file_test_#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(base_path)

    on_exit(fn ->
      File.rm_rf!(base_path)
    end)

    # Real matching must not race the real time limit. The time limit has its own tests.
    {:ok, fs} = FilesystemGateway.new(base_path, match_timeout_ms: :infinity)
    %{fs: fs, base_path: base_path}
  end

  describe "sandbox containment through public tools" do
    setup %{base_path: base_path} do
      sibling_path = base_path <> "2"
      File.mkdir_p!(sibling_path)
      File.write!(Path.join(sibling_path, "secret.txt"), "private content")

      on_exit(fn -> File.rm_rf!(sibling_path) end)

      %{sibling_path: sibling_path, escape_path: "../#{Path.basename(sibling_path)}"}
    end

    test "rejects reading from a sibling sharing the sandbox prefix", %{
      fs: fs,
      escape_path: escape_path
    } do
      path = Path.join(escape_path, "secret.txt")

      assert ReadFileTool.run(ReadFileTool.new(fs), %{"path" => path}) ==
               {:error,
                "Error reading file '#{path}': Path #{escape_path} attempts to escape the sandbox"}
    end

    test "rejects writing to a sibling sharing the sandbox prefix", %{
      fs: fs,
      escape_path: escape_path,
      sibling_path: sibling_path
    } do
      path = Path.join(escape_path, "secret.txt")

      assert {:error, message} =
               WriteFileTool.run(WriteFileTool.new(fs), %{"path" => path, "content" => "changed"})

      assert String.ends_with?(message, "Path #{escape_path} attempts to escape the sandbox")
      assert File.read!(Path.join(sibling_path, "secret.txt")) == "private content"
    end

    test "rejects listing a sibling sharing the sandbox prefix", %{
      fs: fs,
      escape_path: path
    } do
      assert ListFilesTool.run(ListFilesTool.new(fs), %{"path" => path}) ==
               {:error,
                "Error listing files in '#{path}': Path #{path} attempts to escape the sandbox"}
    end

    test "rejects creating a directory in a sibling sharing the sandbox prefix", %{
      fs: fs,
      escape_path: escape_path,
      sibling_path: sibling_path
    } do
      path = Path.join(escape_path, "new_directory")

      assert {:error, message} =
               CreateDirectoryTool.run(CreateDirectoryTool.new(fs), %{"path" => path})

      assert String.ends_with?(message, "Path #{path} attempts to escape the sandbox")
      refute File.exists?(Path.join(sibling_path, "new_directory"))
    end
  end

  describe "file names that leave the directory" do
    setup %{base_path: base_path} do
      outside = base_path <> "_outside"
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret.txt"), "private content")
      File.mkdir_p!(Path.join(base_path, "sub"))
      File.write!(Path.join(base_path, "root.txt"), "root content")
      on_exit(fn -> File.rm_rf!(outside) end)

      %{outside: outside, escape: "../#{Path.basename(outside)}/secret.txt"}
    end

    test "are refused by read, write and find_lines_matching", %{
      fs: fs,
      outside: outside,
      escape: escape
    } do
      assert {:error, read} = FilesystemGateway.read(fs, ".", escape)
      assert {:error, lines} = FilesystemGateway.find_lines_matching(fs, ".", escape, "private")
      assert {:error, write} = FilesystemGateway.write(fs, ".", escape, "changed")
      assert {:error, _} = FilesystemGateway.write(fs, "sub", "../" <> escape, "changed")

      for message <- [read, lines, write] do
        assert String.contains?(message, "attempts to escape the sandbox")
      end

      assert File.read!(Path.join(outside, "secret.txt")) == "private content"
    end

    test "do not reach an absolute path", %{fs: fs, outside: outside} do
      secret = Path.join(outside, "secret.txt")

      assert {:error, _} = FilesystemGateway.read(fs, ".", secret)
      assert {:error, _} = FilesystemGateway.write(fs, ".", secret, "changed")
      assert {:error, _} = FilesystemGateway.find_lines_matching(fs, ".", secret, ".")
      assert File.read!(secret) == "private content"
    end

    test "work with a folder that stays in the sandbox", %{fs: fs} do
      assert :ok = FilesystemGateway.write(fs, ".", "sub/new.txt", "new")
      assert {:ok, "new"} = FilesystemGateway.read(fs, "sub", "../sub/new.txt")
      assert {:ok, "root content"} = FilesystemGateway.read(fs, "sub", "../root.txt")

      assert {:ok, [%{line_number: 1}]} =
               FilesystemGateway.find_lines_matching(fs, "", "sub/new.txt", "new")
    end
  end

  describe "symbolic links" do
    setup %{base_path: base_path} do
      outside = base_path <> "_outside"
      File.mkdir_p!(Path.join(outside, "deep"))
      File.write!(Path.join(outside, "secret.txt"), "private content")
      File.write!(Path.join(outside, "deep/secret.txt"), "private content")
      File.mkdir_p!(Path.join(base_path, "sub"))
      File.write!(Path.join(base_path, "sub/inside.txt"), "public content")
      on_exit(fn -> File.rm_rf!(outside) end)

      link = fn target, name -> File.ln_s!(target, Path.join(base_path, name)) end
      %{outside: outside, link: link}
    end

    test "that lead outside are refused by every tool", %{fs: fs, outside: outside, link: link} do
      link.(outside, "dir_link")
      link.(Path.join(outside, "secret.txt"), "file_link")
      link.("dir_link", "link_to_link")

      calls =
        for file <- ["dir_link/secret.txt", "file_link", "link_to_link/secret.txt"],
            {tool, args} <- [
              {ReadFileTool, %{}},
              {WriteFileTool, %{"content" => "changed"}},
              {FindLinesMatchingTool, %{"pattern" => "private"}}
            ],
            do: {tool, Map.put(args, "path", file)}

      directory_calls =
        for directory <- ["dir_link", "link_to_link/deep"],
            {tool, args} <- [
              {ListFilesTool, %{}},
              {ListAllFilesTool, %{}},
              {FindFilesByGlobTool, %{"pattern" => "**"}},
              {FindFilesContainingTool, %{"pattern" => "private"}}
            ],
            do: {tool, Map.put(args, "path", directory)}

      create = [{CreateDirectoryTool, %{"path" => "dir_link/new/folder"}}]

      for {tool, args} <- calls ++ directory_calls ++ create do
        assert {:error, message} = tool.run(tool.new(fs), args)
        assert String.contains?(message, "attempts to escape the sandbox")
      end

      assert File.read!(Path.join(outside, "secret.txt")) == "private content"
      refute File.exists?(Path.join(outside, "new"))
    end

    test "that lead to a missing outside place do not create it", %{
      fs: fs,
      outside: outside,
      link: link
    } do
      link.(Path.join(outside, "new.txt"), "dangling")
      link.("sub/../../#{Path.basename(outside)}/new.txt", "relative_dangling")

      assert {:error, _} = FilesystemGateway.write(fs, ".", "dangling", "x")
      assert {:error, _} = FilesystemGateway.write(fs, ".", "relative_dangling", "x")
      tool = CreateDirectoryTool.new(fs)
      assert {:error, _} = CreateDirectoryTool.run(tool, %{"path" => "dangling/a"})
      refute File.exists?(Path.join(outside, "new.txt"))
    end

    test "are followed when the target name is not valid Unicode", %{
      fs: fs,
      outside: outside,
      base_path: base_path
    } do
      # File.read_link/1 reports such a link as a normal file.
      raw_target = outside <> "/" <> <<0xFF>>

      if :file.make_symlink(raw_target, Path.join(base_path, "raw")) == :ok do
        assert {:error, message} = FilesystemGateway.write(fs, ".", "raw", "x")
        assert String.contains?(message, "attempts to escape the sandbox")
      end
    end

    test "that stay inside work", %{fs: fs, base_path: base_path, link: link} do
      link.("sub", "sub_link")
      link.(Path.join(base_path, "sub/inside.txt"), "file_link")
      link.("sub/created.txt", "new_link")

      assert {:ok, "public content"} = FilesystemGateway.read(fs, "sub_link", "inside.txt")
      assert {:ok, "public content"} = FilesystemGateway.read(fs, ".", "file_link")
      assert {:ok, ["sub_link/inside.txt"]} = FilesystemGateway.ls(fs, "sub_link")
      assert {:ok, [_]} = FilesystemGateway.find_lines_matching(fs, ".", "file_link", "public")
      assert :ok = FilesystemGateway.write(fs, ".", "new_link", "created")
      assert File.read!(Path.join(base_path, "sub/created.txt")) == "created"

      assert {:ok, ["sub_link/created.txt", "sub_link/inside.txt"]} =
               FilesystemGateway.find_files_by_glob(fs, ".", "sub_link/*.txt")
    end

    test "that form a cycle give an error", %{fs: fs, link: link} do
      link.("loop_b", "loop_a")
      link.("loop_a", "loop_b")

      assert {:error, message} = FilesystemGateway.read(fs, ".", "loop_a")
      assert String.contains?(message, "cannot be resolved")
      assert {:error, _} = FilesystemGateway.write(fs, ".", "loop_a", "x")
    end

    test "are skipped by the recursive searches if they lead outside or nowhere", %{
      fs: fs,
      outside: outside,
      link: link
    } do
      link.(outside, "dir_link")
      link.(Path.join(outside, "secret.txt"), "sub/file_link.txt")
      link.("missing.txt", "dangling.txt")
      link.("loop.txt", "loop.txt")

      assert {:ok, ["sub/inside.txt"]} = FilesystemGateway.list_all_files(fs, ".")
      assert {:ok, ["sub/inside.txt"]} = FilesystemGateway.find_files_containing(fs, ".", "c")
      assert {:ok, ["sub/inside.txt"]} = FilesystemGateway.find_files_by_glob(fs, ".", "**/*.txt")

      assert {:ok, ["sub", "sub/inside.txt"]} =
               FilesystemGateway.find_files_by_glob(fs, ".", "**")

      assert {:ok, ["sub"]} = FilesystemGateway.find_files_by_glob(fs, ".", "*")
      assert {:ok, []} = FilesystemGateway.find_files_by_glob(fs, ".", "dir_link/*")
      assert {:ok, []} = FilesystemGateway.find_files_by_glob(fs, ".", "dir_link")

      # A plain listing shows the names of links, but the targets stay closed.
      assert {:ok, names} = FilesystemGateway.ls(fs, ".")
      assert Enum.sort(names) == ["dangling.txt", "dir_link", "loop.txt", "sub"]
    end

    test "do not make a recursive search visit a directory twice", %{fs: fs, link: link} do
      link.(".", "self")
      link.("..", "sub/up")
      link.("sub", "a_sub_link")

      assert {:ok, ["sub/inside.txt"]} = FilesystemGateway.list_all_files(fs, ".")

      assert {:ok, ["sub/inside.txt"]} =
               FilesystemGateway.find_files_containing(fs, ".", "public")

      deep = String.duplicate("*/", 40) <> "*.txt"

      for pattern <- ["**/*.txt", "*/*.txt", "**/**/*.txt"] do
        assert {:ok, ["sub/inside.txt"]} = FilesystemGateway.find_files_by_glob(fs, ".", pattern)
      end

      assert {:ok, [_]} = FilesystemGateway.find_files_by_glob(fs, ".", deep)
    end

    test "in the base path itself work", %{base_path: base_path, link: link} do
      link.("sub", "base_link")
      base_link = Path.join(base_path, "base_link")
      {:ok, fs} = FilesystemGateway.new(base_link, match_timeout_ms: :infinity)

      assert {:ok, "public content"} = FilesystemGateway.read(fs, ".", "inside.txt")
      assert {:ok, ["inside.txt"]} = FilesystemGateway.list_all_files(fs, ".")
      assert {:ok, ["inside.txt"]} = FilesystemGateway.find_files_by_glob(fs, ".", "*")
      assert :ok = FilesystemGateway.write(fs, ".", "new.txt", "new")
      assert {:error, _} = FilesystemGateway.write(fs, ".", "../new.txt", "new")
    end
  end

  describe "FilesystemGateway.new/1" do
    test "creates gateway with valid directory path", %{base_path: base_path} do
      assert {:ok, %FilesystemGateway{base_path: path}} = FilesystemGateway.new(base_path)
      assert String.contains?(path, "mojentic_file_test")
    end

    test "returns error for non-existent directory" do
      assert {:error, msg} = FilesystemGateway.new("/nonexistent/path")
      assert String.contains?(msg, "not a directory")
    end

    test "normalizes the stored base path", %{base_path: base_path} do
      normalized_base = Path.expand(base_path)

      assert {:ok, %FilesystemGateway{base_path: ^normalized_base}} =
               FilesystemGateway.new(Path.join(base_path, "."))
    end
  end

  describe "FilesystemGateway.new/2" do
    test "sets the time limit for pattern matching", %{base_path: base_path} do
      assert {:ok, %{match_timeout_ms: 1000}} = FilesystemGateway.new(base_path)
      assert %FilesystemGateway{base_path: base_path}.match_timeout_ms == 1000

      for limit <- [1, 5000, :infinity] do
        assert {:ok, %{match_timeout_ms: ^limit}} =
                 FilesystemGateway.new(base_path, match_timeout_ms: limit)
      end
    end

    test "refuses a limit that is not positive", %{base_path: base_path} do
      for limit <- [0, -1, 1.5, nil, 0x100000000] do
        assert_raise ArgumentError, ~r/match_timeout_ms/, fn ->
          FilesystemGateway.new(base_path, match_timeout_ms: limit)
        end
      end

      assert_raise ArgumentError, fn -> FilesystemGateway.new(base_path, match_timeout: 5) end
    end
  end

  describe "FilesystemGateway.resolve_path/2" do
    test "accepts the sandbox directory itself", %{fs: fs, base_path: base_path} do
      assert {:ok, ^base_path} = FilesystemGateway.resolve_path(fs, ".")
    end

    test "accepts descendants when the sandbox is the filesystem root" do
      root = Path.expand("/")
      {:ok, fs} = FilesystemGateway.new(root)
      assert {:ok, path} = FilesystemGateway.resolve_path(fs, "tmp/file.txt")
      assert path == Path.join(root, "tmp/file.txt")
    end

    test "resolves valid relative paths", %{fs: fs} do
      assert {:ok, path} = FilesystemGateway.resolve_path(fs, "test.txt")
      assert String.ends_with?(path, "test.txt")
    end

    test "prevents path traversal attacks", %{fs: fs} do
      assert {:error, msg} = FilesystemGateway.resolve_path(fs, "../../../etc/passwd")
      assert String.contains?(msg, "escape the sandbox")
    end

    test "handles nested paths", %{fs: fs} do
      assert {:ok, path} = FilesystemGateway.resolve_path(fs, "sub/dir/file.txt")
      assert String.ends_with?(path, "sub/dir/file.txt")
    end
  end

  describe "FilesystemGateway.ls/2" do
    test "lists files in directory", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "file1.txt"), "content")
      File.write!(Path.join(base_path, "file2.txt"), "content")

      assert {:ok, files} = FilesystemGateway.ls(fs, ".")
      assert length(files) == 2
      assert "file1.txt" in files
      assert "file2.txt" in files
    end

    test "returns error for non-existent directory", %{fs: fs} do
      assert {:error, msg} = FilesystemGateway.ls(fs, "nonexistent")
      assert String.contains?(msg, "error")
    end

    test "lists files in subdirectory", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      File.write!(Path.join(subdir, "nested.txt"), "content")

      assert {:ok, files} = FilesystemGateway.ls(fs, "subdir")
      assert "subdir/nested.txt" in files
    end
  end

  describe "FilesystemGateway.list_all_files/2" do
    test "recursively lists all files", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "root.txt"), "content")
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      File.write!(Path.join(subdir, "nested.txt"), "content")

      assert {:ok, files} = FilesystemGateway.list_all_files(fs, ".")
      assert length(files) == 2
      assert "root.txt" in files
      assert "subdir/nested.txt" in files
    end

    test "returns empty list for empty directory", %{fs: fs} do
      assert {:ok, []} = FilesystemGateway.list_all_files(fs, ".")
    end

    test "handles deeply nested structures", %{fs: fs, base_path: base_path} do
      deep_path = Path.join([base_path, "a", "b", "c"])
      File.mkdir_p!(deep_path)
      File.write!(Path.join(deep_path, "deep.txt"), "content")

      assert {:ok, files} = FilesystemGateway.list_all_files(fs, ".")
      assert "a/b/c/deep.txt" in files
    end
  end

  describe "FilesystemGateway.find_files_by_glob/3" do
    test "finds files matching pattern", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test.txt"), "content")
      File.write!(Path.join(base_path, "test.md"), "content")
      File.write!(Path.join(base_path, "other.txt"), "content")

      assert {:ok, files} = FilesystemGateway.find_files_by_glob(fs, ".", "test.*")
      assert length(files) == 2
      assert "test.txt" in files
      assert "test.md" in files
    end

    test "handles recursive glob patterns", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      File.write!(Path.join(base_path, "root.txt"), "content")
      File.write!(Path.join(subdir, "nested.txt"), "content")

      assert {:ok, files} = FilesystemGateway.find_files_by_glob(fs, ".", "**/*.txt")
      assert length(files) == 2
    end
  end

  describe "glob patterns" do
    setup %{base_path: base_path} do
      outside = base_path <> "_outside"
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret.txt"), "private content")
      on_exit(fn -> File.rm_rf!(outside) end)

      for file <- [
            "a.txt",
            "lib/b.ex",
            "lib/deep/c.ex",
            ".hidden/d.ex",
            "lib/.dot.ex",
            "[x]/e.ex"
          ] do
        path = Path.join(base_path, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "content")
      end

      %{outside_name: Path.basename(outside), outside: outside}
    end

    test "never list anything outside the sandbox", %{
      fs: fs,
      outside: outside,
      outside_name: outside_name
    } do
      for pattern <- [
            "../*",
            "../#{outside_name}/*",
            "\\.\\./#{outside_name}/*",
            "lib/../../#{outside_name}/*",
            "*/../../#{outside_name}/secret.txt",
            "**/../../#{outside_name}/*",
            "../#{outside_name}/secret.txt",
            Path.join(outside, "*"),
            Path.join(outside, "secret.txt")
          ] do
        assert {pattern, FilesystemGateway.find_files_by_glob(fs, ".", pattern)} ==
                 {pattern, {:ok, []}}
      end
    end

    test "keep the meaning of Path.wildcard/1", %{fs: fs, base_path: base_path} do
      for pattern <- [
            "*",
            "**",
            "**/*",
            "**/*.ex",
            "**/**/*.ex",
            "lib/**/*.{ex,exs}",
            "lib/*",
            "lib/deep/c.ex",
            "lib",
            "*/deep",
            ".hidden/*",
            ".hidden/d.ex",
            "lib/.*",
            "*/.dot.ex",
            "[a-z].txt",
            "?.t?t",
            "missing/*",
            "a.txt/*",
            "/lib/*/",
            "\\[x\\]/*"
          ] do
        expected =
          base_path
          |> Path.join(pattern)
          |> Path.wildcard()
          |> Enum.map(&Path.relative_to(&1, base_path))

        assert {pattern, FilesystemGateway.find_files_by_glob(fs, ".", pattern)} ==
                 {pattern, {:ok, expected}}
      end
    end

    test "can use a parent folder that stays inside", %{fs: fs} do
      assert {:ok, ["a.txt"]} = FilesystemGateway.find_files_by_glob(fs, "lib", "../*.txt")
      assert {:ok, ["a.txt"]} = FilesystemGateway.find_files_by_glob(fs, ".", "*/../*.txt")
    end

    test "search a folder whose name has glob characters", %{fs: fs} do
      assert {:ok, ["[x]/e.ex"]} = FilesystemGateway.find_files_by_glob(fs, "[x]", "*")
    end

    test "that are not valid give an error the model can read", %{fs: fs} do
      tool = FindFilesByGlobTool.new(fs)

      assert {:error, message} =
               FindFilesByGlobTool.run(tool, %{"path" => ".", "pattern" => "*.{ex"})

      assert String.contains?(message, "Invalid glob pattern")
    end
  end

  describe "FilesystemGateway.find_files_containing/3" do
    test "finds files containing text pattern", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "match.txt"), "contains needle here")
      File.write!(Path.join(base_path, "nomatch.txt"), "no pattern here")

      assert {:ok, files} = FilesystemGateway.find_files_containing(fs, ".", "needle")
      assert ["match.txt"] = files
    end

    test "handles regex patterns", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test1.txt"), "function test()")
      File.write!(Path.join(base_path, "test2.txt"), "function other()")
      File.write!(Path.join(base_path, "test3.txt"), "no functions")

      assert {:ok, files} = FilesystemGateway.find_files_containing(fs, ".", "function\\s+\\w+")
      assert length(files) == 2
    end

    test "returns error for invalid regex", %{fs: fs} do
      assert {:error, msg} = FilesystemGateway.find_files_containing(fs, ".", "[invalid(")
      assert String.contains?(msg, "regex")
    end

    test "searches recursively", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      File.write!(Path.join(subdir, "nested.txt"), "find this")

      assert {:ok, files} = FilesystemGateway.find_files_containing(fs, ".", "find this")
      assert ["subdir/nested.txt"] = files
    end
  end

  describe "FilesystemGateway.find_lines_matching/4" do
    test "finds matching lines with line numbers", %{fs: fs, base_path: base_path} do
      content = """
      line 1
      match this line
      line 3
      another match line
      """

      File.write!(Path.join(base_path, "test.txt"), content)

      assert {:ok, matches} = FilesystemGateway.find_lines_matching(fs, ".", "test.txt", "match")
      assert length(matches) == 2
      assert %{line_number: 2, content: "match this line"} in matches
      assert %{line_number: 4, content: "another match line"} in matches
    end

    test "returns empty list when no matches", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test.txt"), "no patterns here")

      assert {:ok, []} = FilesystemGateway.find_lines_matching(fs, ".", "test.txt", "needle")
    end

    test "handles regex patterns", %{fs: fs, base_path: base_path} do
      content = """
      def function1():
      class MyClass:
      def function2():
      """

      File.write!(Path.join(base_path, "test.txt"), content)

      assert {:ok, matches} =
               FilesystemGateway.find_lines_matching(fs, ".", "test.txt", "def\\s+")

      assert length(matches) == 2
    end

    test "returns error for invalid regex", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test.txt"), "content")

      assert {:error, msg} =
               FilesystemGateway.find_lines_matching(fs, ".", "test.txt", "[invalid")

      assert String.contains?(msg, "regex")
    end

    test "returns error for non-existent file", %{fs: fs} do
      assert {:error, msg} =
               FilesystemGateway.find_lines_matching(fs, ".", "nonexistent.txt", "pattern")

      assert String.contains?(msg, "Error reading file")
    end
  end

  describe "a pattern that reaches the match limit of the regex engine" do
    # The limit counts steps, not time, so these results do not depend on the machine.
    @stalling_text String.duplicate("a", 40) <> "!"
    @stalling_pattern "^(a+)+$"

    setup %{base_path: base_path} do
      File.write!(Path.join(base_path, "fine.txt"), "aaa")
      File.write!(Path.join(base_path, "stalling.txt"), "aaa\n" <> @stalling_text)
      File.write!(Path.join(base_path, "stalling_start.txt"), @stalling_text)
      :ok
    end

    test "gives an error from the gateway", %{fs: fs} do
      assert {:error, lines} =
               FilesystemGateway.find_lines_matching(fs, ".", "stalling.txt", @stalling_pattern)

      assert {:error, files} = FilesystemGateway.find_files_containing(fs, ".", @stalling_pattern)

      for message <- [lines, files] do
        assert message == "The regex pattern is too complex for this text: :match_limit"
      end
    end

    test "gives an error from the tools", %{fs: fs} do
      assert {:error, lines} =
               FindLinesMatchingTool.run(FindLinesMatchingTool.new(fs), %{
                 "path" => "stalling.txt",
                 "pattern" => @stalling_pattern
               })

      assert {:error, files} =
               FindFilesContainingTool.run(FindFilesContainingTool.new(fs), %{
                 "path" => ".",
                 "pattern" => @stalling_pattern
               })

      for message <- [lines, files], do: assert(String.contains?(message, "too complex"))
    end

    test "still finds text that needs few steps", %{fs: fs} do
      assert {:ok, [%{line_number: 1, content: "aaa"}]} =
               FilesystemGateway.find_lines_matching(fs, ".", "fine.txt", @stalling_pattern)
    end
  end

  describe "a pattern that needs valid UTF-8" do
    setup %{base_path: base_path} do
      File.write!(Path.join(base_path, "latin1.txt"), <<"first\ncaf", 0xE9>>)
      File.write!(Path.join(base_path, "utf8.txt"), "café")
      :ok
    end

    test "skips other files in a search of files", %{fs: fs} do
      assert {:ok, ["utf8.txt"]} =
               FilesystemGateway.find_files_containing(fs, ".", "(*UTF8)caf")
    end

    test "gives an error for a line with other text", %{fs: fs} do
      assert {:error, "Line 2 is not valid UTF-8"} =
               FilesystemGateway.find_lines_matching(fs, ".", "latin1.txt", "(*UTF8)caf")
    end

    test "does not change the search with other patterns", %{fs: fs} do
      assert {:ok, [%{line_number: 2}]} =
               FilesystemGateway.find_lines_matching(fs, ".", "latin1.txt", "caf")
    end
  end

  describe "FilesystemGateway.read/3" do
    test "reads file content", %{fs: fs, base_path: base_path} do
      content = "Hello, World!"
      File.write!(Path.join(base_path, "test.txt"), content)

      assert {:ok, ^content} = FilesystemGateway.read(fs, ".", "test.txt")
    end

    test "returns error for non-existent file", %{fs: fs} do
      assert {:error, msg} = FilesystemGateway.read(fs, ".", "nonexistent.txt")
      assert String.contains?(msg, "Error reading file")
    end

    test "reads from subdirectory", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      content = "nested content"
      File.write!(Path.join(subdir, "nested.txt"), content)

      assert {:ok, ^content} = FilesystemGateway.read(fs, "subdir", "nested.txt")
    end
  end

  describe "FilesystemGateway.write/4" do
    test "writes content to file", %{fs: fs, base_path: base_path} do
      content = "New content"
      assert :ok = FilesystemGateway.write(fs, ".", "new.txt", content)

      written = File.read!(Path.join(base_path, "new.txt"))
      assert written == content
    end

    test "overwrites existing file", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test.txt"), "old")
      assert :ok = FilesystemGateway.write(fs, ".", "test.txt", "new")

      assert File.read!(Path.join(base_path, "test.txt")) == "new"
    end

    test "writes to subdirectory", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)

      assert :ok = FilesystemGateway.write(fs, "subdir", "nested.txt", "content")
      assert File.read!(Path.join(subdir, "nested.txt")) == "content"
    end

    test "returns error for invalid path", %{fs: fs} do
      assert {:error, msg} = FilesystemGateway.write(fs, "../escape", "test.txt", "content")
      assert String.contains?(msg, "sandbox")
    end
  end

  describe "ListFilesTool" do
    test "has correct descriptor" do
      descriptor = ListFilesTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "list_files"
      assert is_binary(descriptor[:function][:description])
    end

    test "lists files in directory", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "file1.txt"), "content")
      File.write!(Path.join(base_path, "file2.md"), "content")

      tool = ListFilesTool.new(fs)
      assert {:ok, files} = ListFilesTool.run(tool, %{"path" => "."})
      assert length(files) == 2
    end

    test "filters by extension", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "file1.txt"), "content")
      File.write!(Path.join(base_path, "file2.md"), "content")
      File.write!(Path.join(base_path, "file3.txt"), "content")

      tool = ListFilesTool.new(fs)
      assert {:ok, files} = ListFilesTool.run(tool, %{"path" => ".", "extension" => ".txt"})
      assert length(files) == 2
      assert Enum.all?(files, &String.ends_with?(&1, ".txt"))
    end

    test "returns error for invalid path", %{fs: fs} do
      tool = ListFilesTool.new(fs)
      assert {:error, msg} = ListFilesTool.run(tool, %{"path" => "nonexistent"})
      assert String.contains?(msg, "Error listing files")
    end
  end

  describe "ReadFileTool" do
    test "has correct descriptor" do
      descriptor = ReadFileTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "read_file"
    end

    test "reads file content", %{fs: fs, base_path: base_path} do
      content = "File content here"
      File.write!(Path.join(base_path, "test.txt"), content)

      tool = ReadFileTool.new(fs)
      assert {:ok, ^content} = ReadFileTool.run(tool, %{"path" => "test.txt"})
    end

    test "reads file from subdirectory", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      content = "nested"
      File.write!(Path.join(subdir, "nested.txt"), content)

      tool = ReadFileTool.new(fs)
      assert {:ok, ^content} = ReadFileTool.run(tool, %{"path" => "subdir/nested.txt"})
    end

    test "returns error for non-existent file", %{fs: fs} do
      tool = ReadFileTool.new(fs)
      assert {:error, msg} = ReadFileTool.run(tool, %{"path" => "nonexistent.txt"})
      assert String.contains?(msg, "Error reading file")
    end
  end

  describe "WriteFileTool" do
    test "has correct descriptor" do
      descriptor = WriteFileTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "write_file"
    end

    test "writes content to file", %{fs: fs, base_path: base_path} do
      tool = WriteFileTool.new(fs)
      content = "New file content"

      assert {:ok, msg} = WriteFileTool.run(tool, %{"path" => "new.txt", "content" => content})
      assert String.contains?(msg, "Successfully wrote")

      assert File.read!(Path.join(base_path, "new.txt")) == content
    end

    test "writes to nested path", %{fs: fs, base_path: base_path} do
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)

      tool = WriteFileTool.new(fs)

      assert {:ok, _msg} =
               WriteFileTool.run(tool, %{"path" => "subdir/file.txt", "content" => "test"})

      assert File.read!(Path.join(subdir, "file.txt")) == "test"
    end

    test "overwrites existing file", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test.txt"), "old")

      tool = WriteFileTool.new(fs)
      assert {:ok, _msg} = WriteFileTool.run(tool, %{"path" => "test.txt", "content" => "new"})

      assert File.read!(Path.join(base_path, "test.txt")) == "new"
    end
  end

  describe "ListAllFilesTool" do
    test "has correct descriptor" do
      descriptor = ListAllFilesTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "list_all_files"
    end

    test "lists all files recursively", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "root.txt"), "content")
      subdir = Path.join(base_path, "subdir")
      File.mkdir_p!(subdir)
      File.write!(Path.join(subdir, "nested.txt"), "content")

      tool = ListAllFilesTool.new(fs)
      assert {:ok, files} = ListAllFilesTool.run(tool, %{"path" => "."})
      assert length(files) == 2
      assert "root.txt" in files
      assert "subdir/nested.txt" in files
    end
  end

  describe "FindFilesByGlobTool" do
    test "has correct descriptor" do
      descriptor = FindFilesByGlobTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "find_files_by_glob"
    end

    test "finds files by glob pattern", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "test1.txt"), "content")
      File.write!(Path.join(base_path, "test2.txt"), "content")
      File.write!(Path.join(base_path, "other.md"), "content")

      tool = FindFilesByGlobTool.new(fs)
      assert {:ok, files} = FindFilesByGlobTool.run(tool, %{"path" => ".", "pattern" => "*.txt"})
      assert length(files) == 2
    end
  end

  describe "FindFilesContainingTool" do
    test "has correct descriptor" do
      descriptor = FindFilesContainingTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "find_files_containing"
    end

    test "finds files containing pattern", %{fs: fs, base_path: base_path} do
      File.write!(Path.join(base_path, "match.txt"), "contains target text")
      File.write!(Path.join(base_path, "nomatch.txt"), "other content")

      tool = FindFilesContainingTool.new(fs)

      assert {:ok, files} =
               FindFilesContainingTool.run(tool, %{"path" => ".", "pattern" => "target"})

      assert ["match.txt"] = files
    end

    test "returns error for invalid regex", %{fs: fs} do
      tool = FindFilesContainingTool.new(fs)

      assert {:error, msg} =
               FindFilesContainingTool.run(tool, %{"path" => ".", "pattern" => "[invalid"})

      assert String.contains?(msg, "Error finding files")
    end
  end

  describe "FindLinesMatchingTool" do
    test "has correct descriptor" do
      descriptor = FindLinesMatchingTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "find_lines_matching"
    end

    test "finds matching lines", %{fs: fs, base_path: base_path} do
      content = "line 1\nmatch here\nline 3\nmatch again"
      File.write!(Path.join(base_path, "test.txt"), content)

      tool = FindLinesMatchingTool.new(fs)

      assert {:ok, matches} =
               FindLinesMatchingTool.run(tool, %{"path" => "test.txt", "pattern" => "match"})

      assert length(matches) == 2
    end
  end

  describe "CreateDirectoryTool" do
    test "has correct descriptor" do
      descriptor = CreateDirectoryTool.descriptor()

      assert descriptor[:type] == "function"
      assert descriptor[:function][:name] == "create_directory"
    end

    test "creates directory", %{fs: fs, base_path: base_path} do
      tool = CreateDirectoryTool.new(fs)
      assert {:ok, msg} = CreateDirectoryTool.run(tool, %{"path" => "newdir"})
      assert String.contains?(msg, "Successfully created")

      assert File.dir?(Path.join(base_path, "newdir"))
    end

    test "creates nested directories", %{fs: fs, base_path: base_path} do
      tool = CreateDirectoryTool.new(fs)
      assert {:ok, _msg} = CreateDirectoryTool.run(tool, %{"path" => "a/b/c"})

      assert File.dir?(Path.join([base_path, "a", "b", "c"]))
    end

    test "succeeds if directory already exists", %{fs: fs, base_path: base_path} do
      newdir = Path.join(base_path, "existing")
      File.mkdir_p!(newdir)

      tool = CreateDirectoryTool.new(fs)
      assert {:ok, _msg} = CreateDirectoryTool.run(tool, %{"path" => "existing"})
    end

    test "returns error for path traversal", %{fs: fs} do
      tool = CreateDirectoryTool.new(fs)
      assert {:error, msg} = CreateDirectoryTool.run(tool, %{"path" => "../escape"})
      assert String.contains?(msg, "sandbox")
    end
  end
end
