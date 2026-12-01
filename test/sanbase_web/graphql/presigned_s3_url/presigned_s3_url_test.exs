defmodule SanbaseWeb.Graphql.PresignedS3UrlTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.MimicHelpers, only: [called?: 3]

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  alias Sanbase.PresignedS3Url

  setup do
    user = insert(:user)
    conn = setup_jwt_auth(build_conn(), user)
    %{user: user, conn: conn}
  end

  @url "https://s3.eu-central-1.amazonaws.com/api-users-datasets/dataset?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=test_id%2F20221121%2Feu-central-1%2Fs3%2Faws4_request&X-Amz-Date=20221121T100458Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host&X-Amz-Signature=signature"
  test "get a presigned S3 url", context do
    Mimic.stub(PresignedS3Url.S3, :generate_presigned_url, fn _, _, _ ->
      {:ok, @url}
    end)

    url =
      get_presigned_s3_url(context.conn, "dataset")
      |> get_in(["data", "getPresignedS3Url"])

    assert url =~ "https://s3.eu-central-1.amazonaws.com/api-users-datasets/dataset"
  end

  test "presigned url S3 expires", context do
    now = DateTime.utc_now()
    dt = DateTime.utc_now() |> DateTime.add(PresignedS3Url.expires_in() + 10, :second)

    dt_mock =
      [
        fn -> now end,
        fn -> dt end
      ]
      |> Sanbase.Mock.wrap_consecutives(arity: 0)

    Mimic.stub(Sanbase.PresignedS3Url.S3, :utc_now, dt_mock)

    Mimic.stub(PresignedS3Url.S3, :generate_presigned_url, fn _, _, _ ->
      {:ok, @url}
    end)

    # # dt is mocked as now
    _url = get_presigned_s3_url(context.conn, "dataset")

    # # dt is mocked as now + expires_in + 10 seconds
    error_msg =
      get_presigned_s3_url(context.conn, "dataset")
      |> get_in(["errors", Access.at(0), "message"])

    assert called?(Sanbase.PresignedS3Url.S3, :utc_now, [])
    assert error_msg =~ "A presigned S3 URL has been generated and has already expired at"
  end

  test "an empty object returns an error and no URL is generated", context do
    Mimic.stub(PresignedS3Url.S3, :generate_presigned_url, fn _, _, _ ->
      {:ok, @url}
    end)

    result = get_presigned_s3_url(context.conn, "")

    assert get_in(result, ["data", "getPresignedS3Url"]) == nil
    assert get_in(result, ["errors", Access.at(0), "message"]) =~ "object can't be blank"
    refute called?(PresignedS3Url.S3, :generate_presigned_url, [:_, :_, :_])
  end

  test "a whitespace-only object returns an error and no URL is generated", context do
    Mimic.stub(PresignedS3Url.S3, :generate_presigned_url, fn _, _, _ ->
      {:ok, @url}
    end)

    result = get_presigned_s3_url(context.conn, "   ")

    assert get_in(result, ["data", "getPresignedS3Url"]) == nil
    assert get_in(result, ["errors", Access.at(0), "message"]) =~ "object can't be blank"
    refute called?(PresignedS3Url.S3, :generate_presigned_url, [:_, :_, :_])
  end

  test "an object key that is not a plain dataset path is rejected", context do
    Mimic.stub(PresignedS3Url.S3, :generate_presigned_url, fn _, _, _ ->
      {:ok, @url}
    end)

    for object <- [
          "/dataset",
          "a//b",
          "../dataset",
          "datasets/../other",
          "./dataset",
          "data set",
          "dataset?x=1",
          String.duplicate("a", 256),
          String.duplicate("a", 513)
        ] do
      result = get_presigned_s3_url(context.conn, object)

      assert get_in(result, ["data", "getPresignedS3Url"]) == nil
      assert get_in(result, ["errors", Access.at(0), "message"]) =~ "not a valid dataset name"
    end

    refute called?(PresignedS3Url.S3, :generate_presigned_url, [:_, :_, :_])
  end

  test "an object key of the maximum length is stored", context do
    object = String.duplicate("a", 255)

    Mimic.stub(PresignedS3Url.S3, :generate_presigned_url, fn _, _, _ ->
      {:ok, @url}
    end)

    result = get_presigned_s3_url(context.conn, object)

    assert get_in(result, ["data", "getPresignedS3Url"]) == @url
  end

  test "plain dataset paths are accepted" do
    for object <- ["dataset", "datasets/2024/prices.csv.gz", "a-b_c.d/e"] do
      assert PresignedS3Url.valid_object_key?(object)
    end
  end

  defp get_presigned_s3_url(conn, object) do
    query = """
    {
      getPresignedS3Url(object: "#{object}")
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end
end
