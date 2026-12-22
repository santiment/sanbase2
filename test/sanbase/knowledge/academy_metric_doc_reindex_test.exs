defmodule Sanbase.Knowledge.AcademyMetricDocReindexTest do
  @moduledoc "How the Academy reindex stores and refreshes the parsed metric pages."
  use Sanbase.DataCase, async: false

  alias Sanbase.Knowledge.Academy
  alias Sanbase.Knowledge.AcademyArticle
  alias Sanbase.Knowledge.AcademyArticleChunk
  alias Sanbase.Knowledge.AcademyMetricDoc
  alias Sanbase.Repo

  @moduletag capture_log: true
  @path "src/content/docs/resources/metrics/mvrv/index.mdx"

  setup do
    Mimic.stub(Sanbase.AI.Embedding, :generate_embeddings, fn texts, _size ->
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 1536) end)}
    end)

    :ok
  end

  # The academy repository with one page
  defp stub_github(sha, text) do
    test_pid = self()

    Mimic.stub(Req, :get, fn url, _opts ->
      body =
        if url =~ "/git/trees/" do
          %{"tree" => [%{"path" => @path, "type" => "blob", "sha" => sha}]}
        else
          if url =~ @path, do: send(test_pid, :page_fetched)
          %{"content" => Base.encode64(page(text)), "encoding" => "base64", "sha" => sha}
        end

      {:ok, %Req.Response{status: 200, body: body}}
    end)
  end

  defp page(text) do
    """
    ---
    title: MVRV
    ---

    ## Definition

    #{text}
    """
  end

  defp article(), do: Repo.get_by!(AcademyArticle, github_path: @path)

  defp chunk_ids(), do: AcademyArticleChunk |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort()

  test "a new page is stored with its metric doc and the time of its text" do
    stub_github("sha1", "First text.")
    assert Academy.reindex_academy() == :ok

    assert %{metric_doc: %{"definition" => "First text."}, content_updated_at: %DateTime{}} =
             article()

    assert article().metric_doc_version == AcademyMetricDoc.version()
  end

  test "a new parser version parses the page again and keeps the chunks" do
    stub_github("sha1", "First text.")
    :ok = Academy.reindex_academy()
    chunks = chunk_ids()
    old = article()

    old |> AcademyArticle.metric_doc_changeset(nil, 0) |> Repo.update!()
    assert_received :page_fetched

    assert Academy.reindex_academy() == :ok
    assert_received :page_fetched
    assert article().metric_doc["definition"] == "First text."
    assert article().id == old.id
    assert chunk_ids() == chunks

    # Up to date now, so nothing is fetched
    assert Academy.reindex_academy() == :ok
    refute_received :page_fetched
  end

  test "content_updated_at changes only with the text" do
    stub_github("sha1", "First text.")
    :ok = Academy.reindex_academy()

    long_ago = ~U[2020-01-01 00:00:00Z]
    article() |> Ecto.Changeset.change(content_updated_at: long_ago) |> Repo.update!()

    assert Academy.reindex_academy(force: true) == :ok
    assert article().content_updated_at == long_ago

    stub_github("sha2", "Second text.")
    assert Academy.reindex_academy() == :ok
    assert DateTime.after?(article().content_updated_at, long_ago)
    assert article().metric_doc["definition"] == "Second text."
  end
end
