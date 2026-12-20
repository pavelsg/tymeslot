defmodule Tymeslot.Provisioning.StagedFiles do
  @moduledoc """
  Read-only access to a trusted operator's per-invocation staging directory.

  The caller owns the private run directory and leaves it in place until
  provisioning returns. System aliases above that directory are permitted.
  The run directory and entries beneath it must be real directories/files.
  """

  import Bitwise, only: [band: 2]

  alias Tymeslot.Media.{ImageMetadata, MediaValidator, Uploads}

  # Manifest data is JSON configuration; large media is supplied separately.
  @max_manifest_bytes 1_048_576

  defmodule Logo do
    @moduledoc """
    Original, digest-verified bytes and detected format of a staged logo.

    Consumers can install a private copy of these bytes without reopening
    the operator's file after preflight.
    """

    @derive {Inspect, only: [:extension]}
    @enforce_keys [:bytes, :sha256, :extension]
    defstruct @enforce_keys

    @type t :: %__MODULE__{bytes: binary(), sha256: String.t(), extension: String.t()}
  end

  @doc """
  Reads at most 1 MiB of manifest data from an absolute private regular
  file. The caller can safely report the error atom for every refusal.
  """
  @spec read_manifest(term()) :: {:ok, binary()} | {:error, :invalid_manifest}
  def read_manifest(path) do
    with {:ok, path} <- manifest_path(path),
         {:ok, bytes} <-
           read_staged(Path.dirname(path), [Path.basename(path)], @max_manifest_bytes, :manifest) do
      {:ok, bytes}
    else
      _invalid -> {:error, :invalid_manifest}
    end
  end

  @doc """
  Reads a relative regular file in the run directory, verifies the supplied
  SHA-256 and decodes its image bytes with the theme upload limits.
  """
  @spec read_logo(term(), term()) :: {:ok, Logo.t()} | {:error, :invalid_logo}
  def read_logo(manifest_path, %{"file" => file, "sha256" => sha256} = logo)
      when map_size(logo) == 2 and is_binary(sha256) and byte_size(sha256) == 64 do
    with {:ok, manifest_path} <- manifest_path(manifest_path),
         {:ok, expected} <- Base.decode16(sha256, case: :mixed),
         {:ok, parts} <- asset_parts(file),
         {:ok, bytes} <-
           read_staged(Path.dirname(manifest_path), parts, Uploads.max_file_size(:image), :asset),
         ^expected <- :crypto.hash(:sha256, bytes),
         true <- MediaValidator.valid_image?(bytes),
         {:ok, extension} <-
           ImageMetadata.validate_bytes(bytes, Uploads.allowed_extensions(:image)) do
      {:ok,
       %Logo{bytes: bytes, sha256: Base.encode16(expected, case: :lower), extension: extension}}
    else
      _invalid -> {:error, :invalid_logo}
    end
  end

  def read_logo(_manifest_path, _logo), do: {:error, :invalid_logo}

  defp manifest_path(path) when is_binary(path) do
    if valid_path?(path) and Path.type(path) == :absolute and ".." not in Path.split(path) and
         Path.basename(path) not in [".", "/"] and not String.ends_with?(path, "/") do
      # A trailing "/." on the run directory makes lstat follow a symlink.
      # Collapse dot components only after checking the original for traversal.
      {:ok, Path.expand(path)}
    else
      :error
    end
  end

  defp manifest_path(_path), do: :error

  defp valid_path?(path),
    do: path != "" and String.valid?(path) and not String.contains?(path, <<0>>)

  defp asset_parts(file) when is_binary(file) do
    # Reject traversal before any path normalization. Accept ordinary "./"
    # prefixes. Backslashes and drive-letter paths are ambiguous across hosts.
    parts = Path.split(file)

    if valid_path?(file) and Path.type(file) == :relative and ".." not in parts and
         not String.contains?(file, "\\") and not Regex.match?(~r/\A[A-Za-z]:/, file) and
         not String.ends_with?(file, "/") and Path.basename(file) != "." do
      {:ok, Enum.reject(parts, &(&1 == "."))}
    else
      :error
    end
  end

  defp asset_parts(_file), do: :error

  defp read_staged(root, parts, limit, kind) do
    path = Path.join([root | parts])

    with {:ok, expected} <- checked_stat(root, parts, limit, kind),
         {:ok, result} <- File.open(path, [:read, :raw, :binary], &read_opened(&1, expected)),
         {:ok, bytes} <- result,
         {:ok, ^expected} <- checked_stat(root, parts, limit, kind) do
      {:ok, bytes}
    else
      _invalid -> :error
    end
  end

  defp checked_stat(root, parts, limit, kind) do
    with {:ok, %{type: :directory, mode: permissions}} <- File.lstat(root),
         true <- band(permissions, 0o077) == 0,
         {:ok, parent} <- asset_parent(root, Enum.drop(parts, -1)),
         {:ok, %{type: :regular, size: size} = stat} <-
           File.lstat(Path.join(parent, List.last(parts)), time: :posix),
         true <- size in 1..limit and readable_file?(stat.mode, kind) do
      {:ok, identity(stat)}
    else
      _invalid -> :error
    end
  end

  defp asset_parent(directory, []), do: {:ok, directory}

  defp asset_parent(directory, [part | rest]) do
    child = Path.join(directory, part)

    case File.lstat(child) do
      {:ok, %{type: :directory, mode: mode}} when band(mode, 0o022) == 0 ->
        asset_parent(child, rest)

      _invalid ->
        :error
    end
  end

  defp readable_file?(mode, :manifest), do: band(mode, 0o400) != 0 and band(mode, 0o077) == 0
  defp readable_file?(mode, :asset), do: band(mode, 0o444) != 0 and band(mode, 0o022) == 0

  # Never read until the descriptor itself matches the checked pathname.
  # Reading one extra byte also detects growth without allocating beyond
  # the original bounded size. Atime may change during our own read.
  defp read_opened(file, %{size: size} = expected) do
    with {:ok, record} <- :file.read_file_info(file, time: :posix),
         ^expected <- record |> File.Stat.from_record() |> identity(),
         {:ok, bytes} when byte_size(bytes) == size <- :file.read(file, size + 1) do
      {:ok, bytes}
    else
      _invalid -> :error
    end
  end

  defp identity(stat),
    do:
      Map.take(stat, [:type, :major_device, :minor_device, :inode, :mode, :size, :ctime, :mtime])
end
