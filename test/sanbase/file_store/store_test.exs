defmodule Sanbase.FileStoreTest do
  use ExUnit.Case, async: true

  alias Sanbase.FileStore

  test "skips storing non-image variant versions" do
    assert FileStore.transform(:w400, {%{file_name: "report.pdf"}, "scope"}) == :skip
    assert FileStore.transform(:w800, {%{file_name: "data.csv"}, "scope"}) == :skip
    assert FileStore.transform(:w1200, {%{file_name: "clip.mp4"}, "scope"}) == :skip
    assert FileStore.transform(:w2000, {%{file_name: "report.PDF"}, "scope"}) == :skip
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
