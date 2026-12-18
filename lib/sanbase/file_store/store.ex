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

  @doc ~s"""
  Headers stored on the S3 object. Without an explicit content type S3 serves
  the file as `binary/octet-stream`, so browsers download images instead of
  showing them, and editors that import images by URL reject them.
  """
  def s3_object_headers(_version, {file, _scope}) do
    [
      content_type: MIME.from_path(file.file_name),
      cache_control: "max-age=#{@cache_max_age}"
    ]
  end

  @doc ~s"""
  Delete every version of a stored file.

  Unlike `delete/1`, which ignores the response of S3, this reports a failure.
  """
  @spec delete_all_versions(String.t(), String.t()) :: :ok | {:error, String.t()}
  def delete_all_versions(file_name, scope) do
    case __storage() do
      Waffle.Storage.S3 -> file_name |> s3_keys(scope) |> delete_s3_keys()
      _ -> delete({file_name, scope})
    end
  end

  @doc "The S3 keys of every version of a stored file."
  @spec s3_keys(String.t(), String.t()) :: [String.t()]
  def s3_keys(file_name, scope) do
    Enum.map(
      @versions,
      &Waffle.Storage.S3.s3_key(__MODULE__, &1, {%{file_name: file_name}, scope})
    )
  end

  @doc ~s"""
  The S3 keys of every version of the file with this URL, or an empty list when the URL
  is not of a file in our bucket. The URL can be of any version of the file.

  For files we know only the URL of. `filename/2` puts the version in front of the name.
  """
  @spec s3_keys_from_url(String.t()) :: [String.t()]
  def s3_keys_from_url(url) do
    with bucket when is_binary(bucket) <- s3_bucket(),
         %URI{host: host, path: "/" <> path} when path != "" <- URI.parse(url),
         true <- host == bucket <> ".s3.amazonaws.com" do
      key = URI.decode(path)
      {dir, name} = {Path.dirname(key), original_name(Path.basename(key))}

      for version <- @versions do
        name = versioned_name(version, name)
        if dir == ".", do: name, else: Path.join(dir, name)
      end
    else
      _ -> []
    end
  end

  @doc ~s"""
  The URLs of every version of the file with this URL, which can be of any version, or
  an empty list when the URL is not of a file in our bucket.
  """
  @spec version_urls(String.t()) :: [String.t()]
  def version_urls(url) do
    case s3_keys_from_url(url) do
      [] ->
        []

      _keys ->
        %URI{path: path} = uri = URI.parse(url)
        {dir, name} = {Path.dirname(path), original_name(Path.basename(path))}

        for version <- @versions,
            do: URI.to_string(%URI{uri | path: Path.join(dir, versioned_name(version, name))})
    end
  end

  # The name of the original from the name of any version. An original never starts
  # with a version, its name starts with the content hash.
  defp original_name(name) do
    Enum.find_value(@variant_versions, name, fn version ->
      case String.split(name, "#{version}_", parts: 2) do
        ["", original] when original != "" -> original
        _ -> nil
      end
    end)
  end

  defp versioned_name(:original, name), do: name
  defp versioned_name(version, name), do: "#{version}_#{name}"

  @doc "Delete S3 objects. A key that does not exist is a success, as S3 reports it."
  @spec delete_s3_keys([String.t()]) :: :ok | {:error, String.t()}
  def delete_s3_keys(keys) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case s3_bucket() |> ExAws.S3.delete_object(key) |> ExAws.request() do
        {:ok, _} ->
          {:cont, :ok}

        {:error, {:http_error, status, _}} ->
          {:halt, {:error, "S3 responded with HTTP #{status}"}}

        {:error, _} ->
          {:halt, {:error, "Could not reach S3"}}
      end
    end)
  end

  # Helper functions

  defp s3_bucket() do
    case Application.get_env(:waffle, :bucket) do
      {:system, env_var} -> System.get_env(env_var)
      bucket -> bucket
    end
  end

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
