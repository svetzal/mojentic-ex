defmodule Mojentic.LLM.Tools.Sandbox do
  @moduledoc false
  # Tells where paths lead after their symbolic links are followed, and walks directories
  # without a step outside the sandbox. The caller gives absolute, expanded paths.

  # The number of links that one path can follow. Linux has the same limit.
  @max_links 40

  @typedoc """
  A file or directory in the sandbox. `path` is the path as written, `real_path` is the
  location that it leads to, and `type` is the type of that location. `link?` tells if a
  directory holds it as a link.
  """
  @type entry :: %{path: String.t(), real_path: String.t(), type: atom(), link?: boolean()}

  @doc "Tells if a path is the directory or something below it."
  @spec within?(String.t(), String.t()) :: boolean()
  def within?(directory, path) do
    List.starts_with?(Path.split(path), Path.split(directory))
  end

  @doc """
  Follows every symbolic link in an absolute path and gives the location it leads to.

  The location does not have to exist. For a new file, or for a link whose target is
  missing, the result is the place that a write would create.
  """
  @spec real_path(String.t()) :: {:ok, String.t()} | {:error, File.posix() | :badarg}
  def real_path(path) do
    [root | names] = Path.split(path)
    follow(names, root, @max_links)
  end

  defp follow([], location, _links_left), do: {:ok, location}
  defp follow(["." | names], location, links), do: follow(names, location, links)
  defp follow([".." | names], location, links), do: follow(names, Path.dirname(location), links)

  defp follow([name | names], location, links) do
    next = Path.join(location, name)

    # File.read_link/1 reports a link whose target is not valid Unicode as "not a link".
    case :file.read_link_all(next) do
      {:ok, _target} when links == 0 ->
        {:error, :eloop}

      {:ok, target} ->
        follow_target(Path.split(IO.chardata_to_string(target)), names, location, links - 1)

      {:error, reason} when reason in [:einval, :enoent, :enotdir] ->
        follow(names, next, links)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp follow_target([first | rest] = target, names, location, links) do
    case Path.type(first) do
      :absolute -> follow(rest ++ names, first, links)
      _relative -> follow(target ++ names, location, links)
    end
  end

  @doc "Follows the links of a path and refuses a location outside the sandbox."
  @spec locate(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :outside | File.posix() | :badarg}
  def locate(base_path, path) do
    with {:ok, real_base} <- real_path(base_path),
         {:ok, real_path} <- real_path(path) do
      if within?(base_path, path) and within?(real_base, real_path) do
        {:ok, real_path}
      else
        {:error, :outside}
      end
    end
  end

  @doc "Gives the entry at a path, or an error if it is missing or outside the sandbox."
  @spec entry(String.t(), String.t()) :: {:ok, entry()} | {:error, atom()}
  def entry(base_path, path) do
    with {:ok, real_path} <- locate(base_path, path),
         {:ok, stat} <- File.stat(real_path) do
      {:ok, %{path: path, real_path: real_path, type: stat.type, link?: false}}
    end
  end

  @doc """
  Lists the entries of a directory. Leaves out links that lead outside, lead nowhere or
  form a cycle. The list is empty for a directory that cannot be read.
  """
  @spec entries(String.t(), entry()) :: [entry()]
  def entries(base_path, %{type: :directory} = directory) do
    case File.ls(directory.path) do
      {:ok, names} -> Enum.flat_map(names, &child(base_path, directory, &1))
      {:error, _reason} -> []
    end
  end

  def entries(_base_path, _file), do: []

  defp child(base_path, directory, name) do
    path = Path.join(directory.path, name)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        case entry(base_path, path) do
          {:ok, entry} -> [%{entry | link?: true}]
          {:error, _reason} -> []
        end

      {:ok, stat} ->
        real_path = Path.join(directory.real_path, name)
        [%{path: path, real_path: real_path, type: stat.type, link?: false}]

      {:error, _reason} ->
        []
    end
  end

  @doc """
  Visits directories and the directories below them, each location once, and gives each
  with its entries. `keep?` selects the entries by name.

  Linked directories come last, so that a directory that is also reached without a link
  has its own path in the result.
  """
  @spec walk(String.t(), [entry()], (String.t() -> boolean())) :: [{entry(), [entry()]}]
  def walk(base_path, starts, keep? \\ fn _name -> true end) do
    list = fn directory ->
      base_path |> entries(directory) |> Enum.filter(&keep?.(Path.basename(&1.path)))
    end

    visit(starts, [], MapSet.new(), list, [])
  end

  defp visit([], [], _visited, _list, found), do: Enum.reverse(found)

  defp visit([], linked, visited, list, found),
    do: visit(Enum.reverse(linked), [], visited, list, found)

  defp visit([directory | rest], linked, visited, list, found) do
    if MapSet.member?(visited, directory.real_path) do
      visit(rest, linked, visited, list, found)
    else
      entries = list.(directory)

      {children, links} =
        entries
        |> Enum.filter(&(&1.type == :directory))
        |> Enum.split_with(&(not &1.link?))

      visit(
        children ++ rest,
        Enum.reverse(links, linked),
        MapSet.put(visited, directory.real_path),
        list,
        [{directory, entries} | found]
      )
    end
  end
end
