defmodule Sanbase.Insight.ImageUrl do
  @moduledoc """
  Shared module for extracting Sanbase-hosted image URLs from insight text.
  Used by Post.images_cast to link images to posts via DB associations.

  Uploaded file names keep their original name, which can contain spaces
  (e.g. `Screenshot 2026-12-07 143257.png`), and the stored S3 URL keeps those
  spaces unencoded. Inside a double-quoted HTML attribute (`src="..."`) the URL
  may therefore contain spaces and runs until the closing quote. Outside quotes
  (plain text) the URL still ends at the first whitespace. The extension is
  matched case-insensitively (`.PNG`, `.Jpg`, ...).
  """

  case Application.compile_env(:sanbase, :env) do
    :test ->
      def regex() do
        storage_dir = Application.get_env(:waffle, :storage_dir)

        storage_dir =
          if String.last(storage_dir) != "/", do: storage_dir <> "/", else: storage_dir

        prefix = Regex.escape(storage_dir)
        ext = ~S"\.(?i:jpg|png|gif|jpeg)"

        Regex.compile!(~s{(?<=")#{prefix}[^"<>\\r\\n]+#{ext}(?=")|#{prefix}[^\\s"<>]+#{ext}})
      end

    _ ->
      def regex(),
        do:
          ~r{(?<=")https://[a-zA-Z0-9\-\.]*sanbase-images\.s3\.amazonaws\.com/[^"<>\r\n]+\.(?i:jpg|png|gif|jpeg)(?=")|https://[a-zA-Z0-9\-\.]*sanbase-images\.s3\.amazonaws\.com/[^\s"<>]+\.(?i:jpg|png|gif|jpeg)}
  end

  @doc """
  Extract Sanbase-hosted image URLs from text.
  """
  def extract_from_text(nil), do: []
  def extract_from_text(""), do: []

  def extract_from_text(text) do
    regex()
    |> Regex.scan(text)
    |> List.flatten()
  end
end
