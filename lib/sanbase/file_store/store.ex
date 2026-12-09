defmodule Sanbase.FileStore do
  use Waffle.Definition

  @versions [:original, :w400, :w800, :w1200, :w2000]
  @acl :public_read
  @extension_whitelist ~w(.jpg .jpeg .gif .png .pdf .csv .mp4)
  @image_extensions ~w(.jpg .jpeg .gif .png)
  @max_file_size 10 * 1024 * 1024
  @admin_max_file_size 50 * 1024 * 1024
  @cache_max_age 2_592_000

  @variant_versions [:w400, :w800, :w1200, :w2000]

  def allowed_extensions(), do: @extension_whitelist

  @doc ~s"""
  Make a file name safe to use in a URL without encoding.

  Keeps ASCII letters, digits, `.`, `_` and `-`. Every other run of characters
  (spaces, `#`, `?`, `+`, `%`, non-ASCII, ...) becomes a single `-`. The
  extension is lowercased. If nothing safe is left of the base name, `file`
  is used.

      iex> Sanbase.FileStore.safe_file_name("Screenshot 2026-12-07 #1.PNG")
      "Screenshot-2026-12-07-1.png"
  """
  @spec safe_file_name(String.t()) :: String.t()
  def safe_file_name(file_name) when is_binary(file_name) do
    ext = Path.extname(file_name)

    base =
      file_name
      |> Path.basename(ext)
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.replace(~r/-{2,}/, "-")
      |> String.replace(~r/^[-.]+|[-.]+$/, "")

    base = if base == "", do: "file", else: base
    ext = ext |> String.downcase() |> String.replace(~r/[^a-z0-9.]/, "")
    ext = if ext == ".", do: "", else: ext

    base <> ext
  end

  def allowed_file_size(), do: div(max_file_size(), 1024 * 1024)

  @doc ~s"""
  Validate the file size and extension.

  On the admin pod the allowed file size is bigger to uploading
  bigger reports while not allowing users to upload too big images.
  """
  def validate({file, _}) do
    cond do
      not allowed_extension?(file) -> {:error, "invalid_extension"}
      in_memory_file?(file) -> true
      not allowed_size?(file) -> {:error, "file_too_large"}
      true -> true
    end
  end

  def transform(version, {file, _scope}) when version in @variant_versions do
    ext = file.file_name |> Path.extname() |> String.downcase()

    if ext in @image_extensions do
      width = version |> Atom.to_string() |> String.trim_leading("w")
      {:convert, "-strip -resize #{width}x> -quality 85"}
    else
      :skip
    end
  end

  # Waffle.Definition injects a `transform(_, _) -> :noaction` fallback clause
  # which covers the non-variant versions (:original).

  @doc ~s"""
    Generate a filename. The generated file name is in the format `scope_timestamp_name`
    where scope is explicitly passed from outside. That can be some randomly generated
    string, the hash of the file or something else.

    For variant versions (w400, w800, etc.), the version is prepended to the filename.
  """
  def filename(:original, {file, scope}) do
    file_name = Path.basename(file.file_name, Path.extname(file.file_name))
    "#{scope}_#{file_name}"
  end

  def filename(version, {file, scope}) do
    file_name = Path.basename(file.file_name, Path.extname(file.file_name))
    "#{version}_#{scope}_#{file_name}"
  end

  def s3_object_headers(_version, {_file, _scope}) do
    [cache_control: "max-age=#{@cache_max_age}"]
  end

  # Helper functions

  defp allowed_extension?(file) do
    extension = file.file_name |> Path.extname() |> String.downcase()
    Enum.member?(@extension_whitelist, extension)
  end

  defp max_file_size() do
    if System.get_env("CONTAINER_TYPE") in ["all", "admin"] do
      @admin_max_file_size
    else
      @max_file_size
    end
  end

  defp allowed_size?(file) do
    max_file_size = max_file_size()

    case File.stat(file.path) do
      {:ok, %{size: size}} when size <= max_file_size -> true
      _ -> false
    end
  end

  defp in_memory_file?(file) do
    !file.path
  end
end
