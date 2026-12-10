defmodule Sanbase.Insight.ImageUrlTest do
  use ExUnit.Case, async: true

  alias Sanbase.Insight.ImageUrl

  setup do
    storage_dir = Application.get_env(:waffle, :storage_dir)

    storage_dir =
      if String.ends_with?(storage_dir, "/"), do: storage_dir, else: storage_dir <> "/"

    %{dir: storage_dir}
  end

  test "extracts a URL with spaces from a quoted src attribute", %{dir: dir} do
    url = dir <> "abc_1796675891767_Screenshot 2026-12-07 143257.png"
    text = ~s(<p><br /></p><figure><img src="#{url}" /><figcaption></figcaption></figure>)

    assert ImageUrl.extract_from_text(text) == [url]
  end

  test "extracts several quoted URLs in order", %{dir: dir} do
    url1 = dir <> "a b.png"
    url2 = dir <> "c.jpeg"
    text = ~s(<img src="#{url1}" /><p>x</p><img src="#{url2}" />)

    assert ImageUrl.extract_from_text(text) == [url1, url2]
  end

  test "unquoted URLs still stop at whitespace", %{dir: dir} do
    url = dir <> "image.png"
    text = "Example body, urls: #{url} and another.png"

    assert ImageUrl.extract_from_text(text) == [url]
  end

  test "a quoted non-image URL does not swallow a later image URL", %{dir: dir} do
    pdf = dir <> "report final.pdf"
    url = dir <> "chart one.png"
    text = ~s(<a href="#{pdf}">pdf</a><img src="#{url}" />)

    assert ImageUrl.extract_from_text(text) == [url]
  end

  test "matches extensions case-insensitively", %{dir: dir} do
    url1 = dir <> "IMG 0001.PNG"
    url2 = dir <> "photo.Jpeg"
    text = ~s(<img src="#{url1}" /> and #{url2})

    assert ImageUrl.extract_from_text(text) == [url1, url2]
  end

  test "returns empty list for nil and empty text" do
    assert ImageUrl.extract_from_text(nil) == []
    assert ImageUrl.extract_from_text("") == []
  end
end
