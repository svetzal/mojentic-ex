defmodule Mojentic.LLM.Tools.FilesystemGateway do
  @moduledoc """
  A gateway for interacting with the filesystem within a sandboxed base path.

  Every path is checked twice: as written, and after its symbolic links are followed. A
  path that leaves the base path in either form is refused. Links that stay inside work.
  The recursive functions skip links that lead outside, lead nowhere or form a cycle, and
  visit each directory once.

  Patterns can come from a model, so each search has a time limit for its pattern matching.
  See `new/2`.

  Limits: the check and the use of a path are separate steps. Another process that can
  change the sandbox can replace a file or directory with a link between them. A hard link
  to an outside file looks like any other file. Where untrusted processes share the
  directory, use the isolation of the operating system too.
  """

  alias Mojentic.LLM.Tools.Glob
  alias Mojentic.LLM.Tools.Sandbox
  alias Mojentic.LLM.Tools.TimeLimit

  @default_match_timeout_ms 1000

  # The longest time that `receive` can wait.
  @max_match_timeout_ms 0xFFFFFFFF

  defstruct [:base_path, match_timeout_ms: @default_match_timeout_ms]

  @type t :: %__MODULE__{
          base_path: String.t(),
          match_timeout_ms: pos_integer() | :infinity
        }

  @doc """
  Creates a new FilesystemGateway with the specified base path.

  ## Options

  - `:match_timeout_ms` - the longest time that one search can spend on pattern matching, in
    milliseconds, or `:infinity`. Time to read files and directories does not count. A
    search that takes longer gives an error, and no partial result. The default is
    #{@default_match_timeout_ms}.
  """
  @spec new(String.t(), match_timeout_ms: pos_integer() | :infinity) ::
          {:ok, t()} | {:error, String.t()}
  def new(base_path, opts \\ []) do
    [match_timeout_ms: timeout] =
      Keyword.validate!(opts, match_timeout_ms: @default_match_timeout_ms)

    unless timeout == :infinity or (is_integer(timeout) and timeout in 1..@max_match_timeout_ms) do
      raise ArgumentError,
            "match_timeout_ms must be a positive integer or :infinity, got: #{inspect(timeout)}"
    end

    case File.dir?(base_path) do
      true -> {:ok, %__MODULE__{base_path: Path.expand(base_path), match_timeout_ms: timeout}}
      false -> {:error, "Base path #{base_path} is not a directory"}
    end
  end

  @doc """
  Resolves a path relative to the base path and ensures it stays within the sandbox, also
  after its symbolic links are followed. The path does not have to exist.

  Returns the absolute path as written, with its links not replaced.
  """
  @spec resolve_path(t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def resolve_path(%__MODULE__{base_path: base_path}, path) do
    resolved = base_path |> Path.join(path) |> Path.expand()

    case Sandbox.locate(Path.expand(base_path), resolved) do
      {:ok, _real_path} -> {:ok, resolved}
      {:error, :outside} -> {:error, "Path #{path} attempts to escape the sandbox"}
      {:error, reason} -> {:error, "Path #{path} cannot be resolved: #{inspect(reason)}"}
    end
  end

  # The directory and the file must both stay in the sandbox.
  defp resolve_file(fs, path, file_name) do
    with {:ok, _directory} <- resolve_path(fs, path) do
      resolve_path(fs, Path.join(path, file_name))
    end
  end

  @doc """
  Lists files in a directory (non-recursive).
  """
  @spec ls(t(), String.t()) :: {:ok, list(String.t())} | {:error, String.t()}
  def ls(%__MODULE__{base_path: base_path} = fs, path) do
    with {:ok, resolved_path} <- resolve_path(fs, path),
         {:ok, files} <- File.ls(resolved_path) do
      relative_files =
        files
        |> Enum.map(fn file ->
          Path.join(resolved_path, file)
          |> Path.relative_to(base_path)
        end)

      {:ok, relative_files}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "File error: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Lists all files recursively in a directory.
  """
  @spec list_all_files(t(), String.t()) :: {:ok, list(String.t())} | {:error, String.t()}
  def list_all_files(%__MODULE__{base_path: base_path} = fs, path) do
    with {:ok, resolved_path} <- resolve_path(fs, path) do
      files = fs |> walk_files(resolved_path) |> Enum.map(&Path.relative_to(&1.path, base_path))
      {:ok, files}
    end
  end

  defp walk_files(%__MODULE__{base_path: base_path}, resolved_path) do
    for {_directory, entries} <- Sandbox.walk(base_path, existing(base_path, resolved_path)),
        entry <- entries,
        entry.type != :directory,
        do: entry
  end

  defp existing(base_path, path) do
    case Sandbox.entry(base_path, path) do
      {:ok, entry} -> [entry]
      {:error, _reason} -> []
    end
  end

  @doc """
  Finds files and directories whose path matches a glob pattern.

  The pattern has the meaning that `Path.wildcard/1` gives it. Matches outside the sandbox
  are left out of the result, whether they are reached with `..` or through a link. A `..`
  takes away the segment before it.
  """
  @spec find_files_by_glob(t(), String.t(), String.t()) ::
          {:ok, list(String.t())} | {:error, String.t()}
  def find_files_by_glob(%__MODULE__{base_path: base_path} = fs, path, pattern) do
    with {:ok, resolved_path} <- resolve_path(fs, path),
         {:ok, parsed, time_left} <-
           timed(fs, fs.match_timeout_ms, fn -> Glob.parse(pattern) end),
         {:ok, steps} <- parsed,
         {:ok, found} <- glob(steps, existing(base_path, resolved_path), fs, time_left) do
      {:ok, found |> Enum.map(&Path.relative_to(&1.path, base_path)) |> Enum.sort()}
    end
  end

  # Runs one part of the pattern matching of a search. Gives the time left for the rest.
  defp timed(fs, time_left, fun) do
    with {:error, :timeout} <- TimeLimit.run(time_left, fun) do
      {:error, "The pattern matching took longer than the limit of #{fs.match_timeout_ms} ms"}
    end
  end

  defp glob([], entries, _fs, _time_left), do: {:ok, entries}

  defp glob([{:go, name} | steps], entries, fs, time_left) do
    found =
      entries
      |> Enum.map(&(&1.path |> Path.join(name) |> Path.expand()))
      |> Enum.uniq()
      |> Enum.flat_map(&existing(fs.base_path, &1))

    glob(steps, found, fs, time_left)
  end

  defp glob([:descend | steps], entries, fs, time_left) do
    directories =
      for {directory, _entries} <- Sandbox.walk(fs.base_path, entries, &visible?/1), do: directory

    glob(steps, directories, fs, time_left)
  end

  # Links can give one directory many paths. Each directory is read once, so that links
  # that form a cycle do not multiply the work.
  defp glob([{:match, tokens} | steps], entries, fs, time_left) do
    directories = entries |> Enum.sort_by(& &1.link?) |> Enum.uniq_by(& &1.real_path)

    with {:ok, found, time_left} <-
           search(directories, fs, time_left, &matching_entries(&1, tokens, fs.base_path)) do
      glob(steps, Enum.concat(found), fs, time_left)
    end
  end

  defp matching_entries(directory, tokens, base_path) do
    entries = Sandbox.entries(base_path, directory)
    fn -> Enum.filter(entries, &name_matches?(Path.basename(&1.path), tokens)) end
  end

  defp name_matches?(name, tokens), do: visible?(name) and Glob.match?(tokens, name)

  # Reads each item, and matches it within the time that is left. `prepare` reads an item
  # and gives the function that matches it. Stops at the first error.
  defp search(items, fs, time_left, prepare) do
    result =
      Enum.reduce_while(items, {[], time_left}, fn item, {results, time_left} ->
        case timed(fs, time_left, prepare.(item)) do
          {:ok, {:error, message}, _time_left} -> {:halt, {:error, message}}
          {:ok, result, time_left} -> {:cont, {[result | results], time_left}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)

    with {results, time_left} when is_list(results) <- result,
         do: {:ok, Enum.reverse(results), time_left}
  end

  defp visible?(name), do: not String.starts_with?(name, ".")

  @doc """
  Finds files containing text matching a regex pattern.

  Skips a file that cannot be read, or that is not valid UTF-8 when the pattern needs that.
  Gives an error, and no partial result, if the pattern reaches the match limit of the
  regex engine or the time limit of the gateway.
  """
  @spec find_files_containing(t(), String.t(), String.t()) ::
          {:ok, list(String.t())} | {:error, String.t()}
  def find_files_containing(%__MODULE__{base_path: base_path} = fs, path, pattern) do
    with {:ok, resolved_path} <- resolve_path(fs, path),
         {:ok, regex, time_left} <- compile(fs, pattern),
         {:ok, found, _time_left} <-
           fs
           |> walk_files(resolved_path)
           |> Enum.filter(&(&1.type == :regular))
           |> search(fs, time_left, &matching_file(&1.path, regex)) do
      {:ok, found |> Enum.concat() |> Enum.map(&Path.relative_to(&1, base_path))}
    end
  end

  defp matching_file(path, regex) do
    case File.read(path) do
      {:ok, content} -> fn -> match_file(path, content, regex) end
      {:error, _reason} -> fn -> [] end
    end
  end

  defp match_file(path, content, regex) do
    case text_matches?(content, regex) do
      {:ok, true} -> [path]
      {:ok, false} -> []
      {:error, :not_utf8} -> []
      {:error, message} -> {:error, message}
    end
  end

  # The regex pattern is caller-supplied by design (Stacey's owner decision, 2026-11-21).
  # The time limit of the gateway bounds the work.
  # sobelow_skip ["DOS.Regex"]
  defp compile(fs, pattern) do
    case timed(fs, fs.match_timeout_ms, fn -> Regex.compile(pattern) end) do
      {:ok, {:ok, regex}, time_left} -> {:ok, regex, time_left}
      {:ok, {:error, {reason, _}}, _} -> {:error, "Invalid regex pattern: #{inspect(reason)}"}
      {:error, message} -> {:error, message}
    end
  end

  # The regex engine stops a match after a fixed number of steps. The answer is unknown
  # then. Depending on the Elixir version, Regex.match?/2 raises or gives false, so this
  # asks the engine for the reason.
  defp text_matches?(text, regex) do
    case :re.run(text, Regex.re_pattern(regex), [:report_errors, {:capture, :none}]) do
      :match ->
        {:ok, true}

      :nomatch ->
        {:ok, false}

      {:error, reason} ->
        {:error, "The regex pattern is too complex for this text: #{inspect(reason)}"}
    end
  rescue
    # A pattern can switch the engine to UTF-8, which then refuses other text.
    error in ArgumentError ->
      if String.valid?(text), do: reraise(error, __STACKTRACE__), else: {:error, :not_utf8}
  end

  @doc """
  Finds all lines in a file matching a regex pattern.

  Gives an error, and no partial result, if the pattern reaches the match limit of the
  regex engine or the time limit of the gateway, or if it needs valid UTF-8 and the file has
  other text.
  """
  @spec find_lines_matching(t(), String.t(), String.t(), String.t()) ::
          {:ok, list(map())} | {:error, String.t()}
  def find_lines_matching(fs, path, file_name, pattern) do
    with {:ok, file_path} <- resolve_file(fs, path, file_name),
         {:ok, regex, time_left} <- compile(fs, pattern),
         {:ok, content} <- read_file(file_path, "Error reading file #{file_name}"),
         {:ok, lines, _time_left} <- timed(fs, time_left, fn -> match_lines(content, regex) end) do
      lines
    end
  end

  defp match_lines(content, regex) do
    lines = content |> String.split("\n") |> Enum.with_index(1)

    result =
      Enum.reduce_while(lines, [], fn {line, number}, found ->
        case text_matches?(line, regex) do
          {:ok, true} -> {:cont, [%{line_number: number, content: line} | found]}
          {:ok, false} -> {:cont, found}
          {:error, :not_utf8} -> {:halt, {:error, "Line #{number} is not valid UTF-8"}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)

    with found when is_list(found) <- result, do: {:ok, Enum.reverse(found)}
  end

  defp read_file(file_path, error_prefix) do
    with {:error, reason} <- File.read(file_path) do
      {:error, "#{error_prefix}: #{inspect(reason)}"}
    end
  end

  @doc """
  Reads the content of a file.
  """
  @spec read(t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def read(fs, path, file_name) do
    with {:ok, file_path} <- resolve_file(fs, path, file_name) do
      read_file(file_path, "Error reading file")
    end
  end

  @doc """
  Writes content to a file.
  """
  @spec write(t(), String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def write(fs, path, file_name, content) do
    with {:ok, file_path} <- resolve_file(fs, path, file_name) do
      case File.write(file_path, content) do
        :ok -> :ok
        {:error, reason} -> {:error, "Error writing file: #{inspect(reason)}"}
      end
    end
  end
end

defmodule Mojentic.LLM.Tools.ListFilesTool do
  @moduledoc """
  Tool for listing files in a directory (non-recursive).
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "list_files",
        description:
          "List files in the specified directory (non-recursive), optionally filtered by extension. Use this when you need to see what files are available in a specific directory without including subdirectories.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The path relative to the sandbox root to list files from. For example, '.' for the root directory, 'src' for the src directory, or 'docs/images' for a nested directory."
            },
            extension: %{
              type: "string",
              description:
                "The file extension to filter by (e.g., '.py', '.txt', '.md'). If not provided, all files will be listed. For example, using '.py' will only list Python files in the directory."
            }
          },
          additionalProperties: false,
          required: ["path"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")
    extension = Map.get(args, "extension")

    case FilesystemGateway.ls(fs, path) do
      {:ok, files} ->
        filtered =
          if extension do
            Enum.filter(files, &String.ends_with?(&1, extension))
          else
            files
          end

        {:ok, filtered}

      {:error, reason} ->
        {:error, "Error listing files in '#{path}': #{reason}"}
    end
  end
end

defmodule Mojentic.LLM.Tools.ReadFileTool do
  @moduledoc """
  Tool for reading the entire content of a file.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "read_file",
        description:
          "Read the entire content of a file as a string. Use this when you need to access or analyze the complete contents of a file.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The full relative path including the filename of the file to read. For example, 'README.md' for a file in the root directory, 'src/main.py' for a file in the src directory, or 'docs/images/diagram.png' for a file in a nested directory."
            }
          },
          additionalProperties: false,
          required: ["path"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")
    {directory, file_name} = split_path(path)

    case FilesystemGateway.read(fs, directory, file_name) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "Error reading file '#{path}': #{reason}"}
    end
  end

  defp split_path(path) do
    directory = Path.dirname(path)
    file_name = Path.basename(path)
    {directory, file_name}
  end
end

defmodule Mojentic.LLM.Tools.WriteFileTool do
  @moduledoc """
  Tool for writing content to a file, completely overwriting any existing content.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "write_file",
        description:
          "Write content to a file, completely overwriting any existing content. Use this when you want to replace the entire contents of a file with new content.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The full relative path including the filename where the file should be written. For example, 'output.txt' for a file in the root directory, 'src/main.py' for a file in the src directory, or 'docs/images/diagram.png' for a file in a nested directory."
            },
            content: %{
              type: "string",
              description:
                "The content to write to the file. This will completely replace any existing content in the file. For example, 'Hello, world!' for a simple text file, or a JSON string for a configuration file."
            }
          },
          additionalProperties: false,
          required: ["path", "content"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")
    content = Map.get(args, "content")
    {directory, file_name} = split_path(path)

    case FilesystemGateway.write(fs, directory, file_name, content) do
      :ok -> {:ok, "Successfully wrote to #{path}"}
      {:error, reason} -> {:error, "Error writing to file '#{path}': #{reason}"}
    end
  end

  defp split_path(path) do
    directory = Path.dirname(path)
    file_name = Path.basename(path)
    {directory, file_name}
  end
end

defmodule Mojentic.LLM.Tools.ListAllFilesTool do
  @moduledoc """
  Tool for listing all files recursively in a directory.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "list_all_files",
        description:
          "List all files recursively in the specified directory, including files in subdirectories. Use this when you need a complete inventory of all files in a directory and its subdirectories.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The path relative to the sandbox root to list files from recursively. For example, '.' for the root directory and all subdirectories, 'src' for the src directory and all its subdirectories, or 'docs/images' for a nested directory and its subdirectories."
            }
          },
          additionalProperties: false,
          required: ["path"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")

    case FilesystemGateway.list_all_files(fs, path) do
      {:ok, files} -> {:ok, files}
      {:error, reason} -> {:error, "Error listing files recursively in '#{path}': #{reason}"}
    end
  end
end

defmodule Mojentic.LLM.Tools.FindFilesByGlobTool do
  @moduledoc """
  Tool for finding files matching a glob pattern.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "find_files_by_glob",
        description:
          "Find files matching a glob pattern in the specified directory. Use this when you need to locate files with specific patterns in their names or paths (e.g., all Python files with '*.py' or all text files in any subdirectory with '**/*.txt').",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The path relative to the sandbox root to search in. For example, '.' for the root directory, 'src' for the src directory, or 'docs/images' for a nested directory."
            },
            pattern: %{
              type: "string",
              description:
                "The glob pattern to match files against. Examples: '*.py' for all Python files in the specified directory, '**/*.txt' for all text files in the specified directory and any subdirectory, or '**/*test*.py' for all Python files with 'test' in their name in the specified directory and any subdirectory."
            }
          },
          additionalProperties: false,
          required: ["path", "pattern"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")
    pattern = Map.get(args, "pattern")

    case FilesystemGateway.find_files_by_glob(fs, path, pattern) do
      {:ok, files} ->
        {:ok, files}

      {:error, reason} ->
        {:error, "Error finding files with pattern '#{pattern}' in '#{path}': #{reason}"}
    end
  end
end

defmodule Mojentic.LLM.Tools.FindFilesContainingTool do
  @moduledoc """
  Tool for finding files containing text matching a regex pattern.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "find_files_containing",
        description:
          "Find files containing text matching a regex pattern in the specified directory. Use this when you need to search for specific content across multiple files, such as finding all files that contain a particular function name or text string.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The path relative to the sandbox root to search in. For example, '.' for the root directory, 'src' for the src directory, or 'docs/images' for a nested directory."
            },
            pattern: %{
              type: "string",
              description:
                "The regex pattern to search for in files. Examples: 'function\\s+main' to find files containing a main function, 'import\\s+os' to find files importing the os module, or 'TODO|FIXME' to find files containing TODO or FIXME comments. The pattern uses Elixir's Regex module syntax."
            }
          },
          additionalProperties: false,
          required: ["path", "pattern"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")
    pattern = Map.get(args, "pattern")

    case FilesystemGateway.find_files_containing(fs, path, pattern) do
      {:ok, files} ->
        {:ok, files}

      {:error, reason} ->
        {:error, "Error finding files containing pattern '#{pattern}' in '#{path}': #{reason}"}
    end
  end
end

defmodule Mojentic.LLM.Tools.FindLinesMatchingTool do
  @moduledoc """
  Tool for finding all lines in a file matching a regex pattern.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "find_lines_matching",
        description:
          "Find all lines in a file matching a regex pattern, returning both line numbers and content. Use this when you need to locate specific patterns within a single file and need to know exactly where they appear.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The full relative path including the filename of the file to search in. For example, 'README.md' for a file in the root directory, 'src/main.py' for a file in the src directory, or 'docs/images/diagram.png' for a file in a nested directory."
            },
            pattern: %{
              type: "string",
              description:
                "The regex pattern to match lines against. Examples: 'def\\s+\\w+' to find all function definitions, 'class\\s+\\w+' to find all class definitions, or 'TODO|FIXME' to find all TODO or FIXME comments. The pattern uses Elixir's Regex module syntax."
            }
          },
          additionalProperties: false,
          required: ["path", "pattern"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")
    pattern = Map.get(args, "pattern")
    {directory, file_name} = split_path(path)

    case FilesystemGateway.find_lines_matching(fs, directory, file_name, pattern) do
      {:ok, lines} ->
        {:ok, lines}

      {:error, reason} ->
        {:error, "Error finding lines matching pattern '#{pattern}' in file '#{path}': #{reason}"}
    end
  end

  defp split_path(path) do
    directory = Path.dirname(path)
    file_name = Path.basename(path)
    {directory, file_name}
  end
end

defmodule Mojentic.LLM.Tools.CreateDirectoryTool do
  @moduledoc """
  Tool for creating a new directory.
  """

  @behaviour Mojentic.LLM.Tools.Tool

  alias Mojentic.LLM.Tools.FilesystemGateway

  defstruct [:fs]

  @type t :: %__MODULE__{
          fs: FilesystemGateway.t()
        }

  @spec new(FilesystemGateway.t()) :: t()
  def new(fs), do: %__MODULE__{fs: fs}

  @impl true
  def descriptor do
    %{
      type: "function",
      function: %{
        name: "create_directory",
        description:
          "Create a new directory at the specified path. If the directory already exists, this operation will succeed without error. Use this when you need to create a directory structure before writing files to it.",
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description:
                "The relative path where the directory should be created. For example, 'new_folder' for a directory in the root, 'src/new_folder' for a directory in the src directory, or 'docs/images/new_folder' for a nested directory. Parent directories will be created automatically if they don't exist."
            }
          },
          additionalProperties: false,
          required: ["path"]
        }
      }
    }
  end

  @impl true
  def run(%__MODULE__{fs: fs}, args) do
    path = Map.get(args, "path")

    case FilesystemGateway.resolve_path(fs, path) do
      {:ok, resolved_path} ->
        case File.mkdir_p(resolved_path) do
          :ok -> {:ok, "Successfully created directory '#{path}'"}
          {:error, reason} -> {:error, "Error creating directory '#{path}': #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
