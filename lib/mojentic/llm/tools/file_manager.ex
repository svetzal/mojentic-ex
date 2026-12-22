defmodule Mojentic.LLM.Tools.FilesystemGateway do
  @moduledoc """
  A gateway for interacting with the filesystem within a sandboxed base path.

  Every path is checked twice: as written, and after its symbolic links are followed. A
  path that leaves the base path in either form is refused. Links that stay inside work.
  The recursive functions skip links that lead outside, lead nowhere or form a cycle, and
  visit each directory once.

  Limits: the check and the use of a path are separate steps. Another process that can
  change the sandbox can replace a file or directory with a link between them. A hard link
  to an outside file looks like any other file. Where untrusted processes share the
  directory, use the isolation of the operating system too.
  """

  alias Mojentic.LLM.Tools.Glob
  alias Mojentic.LLM.Tools.Sandbox

  defstruct [:base_path]

  @type t :: %__MODULE__{
          base_path: String.t()
        }

  @doc """
  Creates a new FilesystemGateway with the specified base path.
  """
  @spec new(String.t()) :: {:ok, t()} | {:error, String.t()}
  def new(base_path) do
    case File.dir?(base_path) do
      true -> {:ok, %__MODULE__{base_path: Path.expand(base_path)}}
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
  are left out of the result, whether they are reached with `..` or through a link.
  """
  @spec find_files_by_glob(t(), String.t(), String.t()) ::
          {:ok, list(String.t())} | {:error, String.t()}
  def find_files_by_glob(%__MODULE__{base_path: base_path} = fs, path, pattern) do
    with {:ok, resolved_path} <- resolve_path(fs, path),
         {:ok, steps} <- Glob.parse(pattern) do
      files =
        steps
        |> Enum.reduce(existing(base_path, resolved_path), &glob_step(&1, &2, base_path))
        |> Enum.map(&Path.relative_to(&1.path, base_path))
        |> Enum.sort()

      {:ok, files}
    end
  end

  defp glob_step({:go, name}, entries, base_path) do
    entries
    |> Enum.map(&(&1.path |> Path.join(name) |> Path.expand()))
    |> Enum.uniq()
    |> Enum.flat_map(&existing(base_path, &1))
  end

  defp glob_step(:descend, entries, base_path) do
    for {directory, _entries} <- Sandbox.walk(base_path, entries, &visible?/1), do: directory
  end

  # Links can give one directory many paths. Each directory is read once, so that links
  # that form a cycle do not multiply the work.
  defp glob_step({:match, tokens}, entries, base_path) do
    directories = entries |> Enum.sort_by(& &1.link?) |> Enum.uniq_by(& &1.real_path)

    for directory <- directories,
        entry <- Sandbox.entries(base_path, directory),
        name = Path.basename(entry.path),
        visible?(name) and Glob.match?(tokens, name),
        do: entry
  end

  defp visible?(name), do: not String.starts_with?(name, ".")

  @doc """
  Finds files containing text matching a regex pattern.

  Gives an error, and no partial result, if the pattern reaches the match limit of the
  regex engine.
  """
  @spec find_files_containing(t(), String.t(), String.t()) ::
          {:ok, list(String.t())} | {:error, String.t()}
  # The regex pattern is caller-supplied by design (Stacey's owner decision, 2026-11-21).
  # sobelow_skip ["DOS.Regex"]
  def find_files_containing(%__MODULE__{base_path: base_path} = fs, path, pattern) do
    with {:ok, resolved_path} <- resolve_path(fs, path),
         {:ok, regex} <- Regex.compile(pattern),
         {:ok, files} <-
           fs |> walk_files(resolved_path) |> filter_matching(&file_matches?(&1, regex)) do
      {:ok, Enum.map(files, &Path.relative_to(&1.path, base_path))}
    else
      {:error, {reason, _}} ->
        {:error, "Invalid regex pattern: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp file_matches?(%{type: :regular, path: path}, regex) do
    case File.read(path) do
      {:ok, content} -> text_matches?(content, regex)
      {:error, _reason} -> {:ok, false}
    end
  end

  defp file_matches?(_special_file, _regex), do: {:ok, false}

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
  end

  # Keeps the items that match, and stops at the first error.
  defp filter_matching(items, matches?) do
    result =
      Enum.reduce_while(items, [], fn item, found ->
        case matches?.(item) do
          {:ok, true} -> {:cont, [item | found]}
          {:ok, false} -> {:cont, found}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)

    with found when is_list(found) <- result, do: {:ok, Enum.reverse(found)}
  end

  @doc """
  Finds all lines in a file matching a regex pattern.

  Gives an error, and no partial result, if the pattern reaches the match limit of the
  regex engine.
  """
  @spec find_lines_matching(t(), String.t(), String.t(), String.t()) ::
          {:ok, list(map())} | {:error, String.t()}
  # The regex pattern is caller-supplied by design (Stacey's owner decision, 2026-11-21).
  # sobelow_skip ["DOS.Regex"]
  def find_lines_matching(fs, path, file_name, pattern) do
    with {:ok, file_path} <- resolve_file(fs, path, file_name),
         {:ok, regex} <- Regex.compile(pattern) do
      case File.read(file_path) do
        {:ok, content} ->
          lines = content |> String.split("\n") |> Enum.with_index(1)

          with {:ok, matching} <-
                 filter_matching(lines, fn {line, _number} -> text_matches?(line, regex) end) do
            {:ok,
             Enum.map(matching, fn {line, number} -> %{line_number: number, content: line} end)}
          end

        {:error, reason} ->
          {:error, "Error reading file #{file_name}: #{inspect(reason)}"}
      end
    else
      {:error, {reason, _}} ->
        {:error, "Invalid regex pattern: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Reads the content of a file.
  """
  @spec read(t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def read(fs, path, file_name) do
    with {:ok, file_path} <- resolve_file(fs, path, file_name) do
      case File.read(file_path) do
        {:ok, content} -> {:ok, content}
        {:error, reason} -> {:error, "Error reading file: #{inspect(reason)}"}
      end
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
