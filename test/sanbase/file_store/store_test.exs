defmodule Sanbase.FileStoreTest do
  use ExUnit.Case, async: false

  alias Sanbase.FileStore

  test "skips storing non-image variant versions" do
    assert FileStore.transform(:w400, {%{file_name: "report.pdf"}, "scope"}) == :skip
    assert FileStore.transform(:w800, {%{file_name: "data.csv"}, "scope"}) == :skip
    assert FileStore.transform(:w1200, {%{file_name: "clip.mp4"}, "scope"}) == :skip
    assert FileStore.transform(:w2000, {%{file_name: "report.PDF"}, "scope"}) == :skip
  end

  describe "s3_keys_from_url/1" do
    setup do
      previous = System.get_env("POSTS_IMAGE_BUCKET")
      System.put_env("POSTS_IMAGE_BUCKET", "test-images")

      on_exit(fn ->
        if previous,
          do: System.put_env("POSTS_IMAGE_BUCKET", previous),
          else: System.delete_env("POSTS_IMAGE_BUCKET")
      end)
    end

    test "returns the decoded key of every version" do
      assert FileStore.s3_keys_from_url(
               "https://test-images.s3.amazonaws.com/uploads/hash_my%20photo.png"
             ) == [
               "uploads/hash_my photo.png",
               "uploads/w400_hash_my photo.png",
               "uploads/w800_hash_my photo.png",
               "uploads/w1200_hash_my photo.png",
               "uploads/w2000_hash_my photo.png"
             ]
    end

    test "returns every version from the URL of any version" do
      keys =
        FileStore.s3_keys_from_url("https://test-images.s3.amazonaws.com/uploads/hash_photo.png")

      assert FileStore.s3_keys_from_url(
               "https://test-images.s3.amazonaws.com/uploads/w800_hash_photo.png"
             ) == keys

      assert FileStore.version_urls(
               "https://test-images.s3.amazonaws.com/uploads/w400_hash_my%20photo.png"
             ) == [
               "https://test-images.s3.amazonaws.com/uploads/hash_my%20photo.png",
               "https://test-images.s3.amazonaws.com/uploads/w400_hash_my%20photo.png",
               "https://test-images.s3.amazonaws.com/uploads/w800_hash_my%20photo.png",
               "https://test-images.s3.amazonaws.com/uploads/w1200_hash_my%20photo.png",
               "https://test-images.s3.amazonaws.com/uploads/w2000_hash_my%20photo.png"
             ]

      assert FileStore.version_urls("https://example.com/uploads/w400_photo.png") == []
    end

    test "ignores everything that is not in our bucket" do
      assert FileStore.s3_keys_from_url("https://example.com/uploads/photo.png") == []
      assert FileStore.s3_keys_from_url("https://test-images.s3.amazonaws.com/") == []
      assert FileStore.s3_keys_from_url("/uploads/photo.png") == []
      assert FileStore.s3_keys_from_url("") == []
    end
  end

  describe "s3_object_headers/2" do
    test "sets the content type from the file extension" do
      for {name, type} <- [
            {"chart.png", "image/png"},
            {"chart.PNG", "image/png"},
            {"photo.jpg", "image/jpeg"},
            {"photo.jpeg", "image/jpeg"},
            {"anim.gif", "image/gif"},
            {"report.pdf", "application/pdf"},
            {"data.csv", "text/csv"},
            {"clip.mp4", "video/mp4"}
          ],
          version <- [:original, :w400, :w2000] do
        headers = FileStore.s3_object_headers(version, {%{file_name: name}, "scope"})
        assert Keyword.fetch!(headers, :content_type) == type
        assert Keyword.fetch!(headers, :cache_control) == "max-age=2592000"
      end
    end
  end

  describe "safe_file_name/1" do
    test "replaces spaces with dashes" do
      assert FileStore.safe_file_name("Screenshot 2026-12-07 143257.png") ==
               "Screenshot-2026-12-07-143257.png"
    end

    test "replaces URL-unsafe characters and collapses runs" do
      assert FileStore.safe_file_name("Chart #1 (final)?+v2.png") == "Chart-1-final-v2.png"
    end

    test "lowercases the extension" do
      assert FileStore.safe_file_name("IMG_0001.PNG") == "IMG_0001.png"
      assert FileStore.safe_file_name("photo.JPeG") == "photo.jpeg"
    end

    test "keeps already safe names unchanged" do
      assert FileStore.safe_file_name("image.png") == "image.png"
      assert FileStore.safe_file_name("my_file-1.2.jpg") == "my_file-1.2.jpg"
    end

    test "trims leading and trailing separators" do
      assert FileStore.safe_file_name("  -my image- .png") == "my-image.png"
    end

    test "falls back to a default base name when nothing safe is left" do
      assert FileStore.safe_file_name("скрийншот.png") == "file.png"
    end

    test "handles names without an extension" do
      assert FileStore.safe_file_name("my file") == "my-file"
    end
  end
end
