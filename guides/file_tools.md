# Example: File Tools

The file tools let a model work with files inside one directory, the sandbox. They are
reference implementations: use them directly, or adapt them.

Each tool takes a `Mojentic.LLM.Tools.FilesystemGateway`, which holds the sandbox and checks
every path.

## Available Tools

The modules are in `Mojentic.LLM.Tools`.

| Module | Tool name | Purpose |
|--------|-----------|---------|
| `ListFilesTool` | `list_files` | List one directory, with an optional extension filter |
| `ListAllFilesTool` | `list_all_files` | List a directory and its subdirectories |
| `ReadFileTool` | `read_file` | Read a file |
| `WriteFileTool` | `write_file` | Write a file and replace its content |
| `CreateDirectoryTool` | `create_directory` | Create a directory and its parents |
| `FindFilesByGlobTool` | `find_files_by_glob` | Find files and directories by path |
| `FindFilesContainingTool` | `find_files_containing` | Find files by content, with a regular expression |
| `FindLinesMatchingTool` | `find_lines_matching` | Find lines in a file, with a regular expression |

## Usage

```elixir
alias Mojentic.LLM.{Broker, Message}
alias Mojentic.LLM.Tools.{FilesystemGateway, ReadFileTool, WriteFileTool}

broker = Broker.new("qwen3:32b", Mojentic.LLM.Gateways.Ollama)

{:ok, files} = FilesystemGateway.new("./workspace")
tools = [ReadFileTool.new(files), WriteFileTool.new(files)]

messages = [
  Message.user("Create a file named 'hello.txt' with the content 'Hello, World!'")
]

{:ok, response} = Broker.generate(broker, messages, tools)
```

The directory must exist before you create the gateway.

## Security

### Paths

The gateway refuses a path that leads outside the sandbox. It checks the path as written, and
again after it follows the symbolic links in it. This includes paths of new files and folders.
The tool then returns an error, and the model can read it.

Symbolic links that stay inside the sandbox work. The searches treat links in this way:

- They skip a link that leads outside, leads nowhere or forms a cycle.
- They read each directory once. Files in a linked directory have the path without the link,
  if the search finds that path too.

`list_files` shows the name of every entry, also of a link that leads outside. The target stays
closed.

The sandbox has these limits:

- The gateway checks a path and then uses it. Another process that can change the sandbox can
  put a link there between the two steps.
- A hard link to an outside file looks like any other file.

If untrusted processes can write to the directory, use the isolation of the operating system too,
such as a container.

### Glob patterns

A glob has the meaning that `Path.wildcard/1` gives it. `*` stands for any text in one name, `?`
for one character, `[a-z]` for one character of a set and `{ex,exs}` for one of the alternatives.
`**` searches all subdirectories. Wildcards do not find names that start with a dot. A `..` takes
away the segment before it.

Matches outside the sandbox are left out of the result. A pattern that is not valid gives an error.

### Regular expressions

The regular expression comes from the caller, and thus from the model. The regex engine stops a
match that needs too many steps. The search then gives an error, and no partial result.

A pattern can ask the engine for UTF-8 text. Then `find_files_containing` skips a file that is not
valid UTF-8, and `find_lines_matching` gives an error.

### Time limit

Some patterns take a very long time to match. Each search with a glob or a regular expression can
thus spend at most 1000 ms on matching. Time to read files and directories does not count. A
search that passes the limit gives an error, and no partial result. Change the limit for large
directories:

```elixir
{:ok, files} = FilesystemGateway.new("./workspace", match_timeout_ms: 5_000)
```

Use `:infinity` for no limit, only if you control the patterns.

The matching runs in a process of its own, which stops at the limit or when the caller stops.
