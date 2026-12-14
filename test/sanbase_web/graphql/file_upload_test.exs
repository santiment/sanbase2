defmodule SanbaseWeb.Graphql.FileUploadTest do
  use SanbaseWeb.ConnCase, async: true

  alias Sanbase.Accounts.User
  alias Sanbase.Repo
  alias Sanbase.Insight.PostImage

  import SanbaseWeb.Graphql.TestHelpers

  setup do
    user =
      %User{
        salt: User.generate_salt(),
        san_balance: Decimal.mult(Decimal.new(10), Sanbase.SantimentContract.decimals_expanded()),
        san_balance_updated_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second),
        privacy_policy_accepted: true
      }
      |> Repo.insert!()

    conn = setup_jwt_auth(build_conn(), user)

    {:ok, conn: conn, user: user}
  end

  @test_file_path "#{File.cwd!()}/test/sanbase_web/graphql/assets/image.png"
  @test_file_name "image.png"
  @test_file_hash "93498f1c53ce9873e87ccf27ba5ad8f3094e50cf49e8d5f6196af8a56b82210b"
  @test_file_hash_algorithm "sha256"
  @invalid_test_file_path "#{File.cwd!()}/test/sanbase_web/graphql/assets/image_not_supported_extension.vxml"
  @invalid_test_file_name "image_not_supported_extension.vxml"

  test "a file sent inside the variables is rejected", %{conn: conn} do
    mutation = """
      mutation($images: [Upload]) {
        uploadImage(images: $images){ fileName }
      }
    """

    upload = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: @test_file_name,
      path: @test_file_path
    }

    result =
      conn
      |> post("/graphql", %{"query" => mutation, "variables" => %{"images" => [upload]}})
      |> json_response(400)

    assert [%{"message" => message}] = result["errors"]
    assert message =~ "separate multipart parts"
  end

  test "uploading without images returns an error", %{conn: conn} do
    mutation = """
      mutation {
        uploadImage(images: [null]){ fileName }
      }
    """

    result = conn |> post("/graphql", %{"query" => mutation}) |> json_response(200)

    assert [%{"message" => message}] = result["errors"]
    assert message =~ "uploaded file"
  end

  test "upload an image", %{conn: conn} do
    mutation = """
      mutation {
        uploadImage(images: ["img"]){
          fileName
          contentHash,
          imageUrl
        }
      }
    """

    upload = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: @test_file_name,
      path: @test_file_path
    }

    result =
      conn
      |> post("/graphql", %{"query" => mutation, "img" => upload})

    [image_data] = json_response(result, 200)["data"]["uploadImage"]

    test_file_content = File.read!(@test_file_path)
    saved_file_content = File.read!(image_data["imageUrl"])

    assert image_data["contentHash"] == @test_file_hash

    assert String.ends_with?(image_data["fileName"], @test_file_name)
    assert test_file_content == saved_file_content
  end

  test "upload an image whose name has spaces and unsafe characters", %{conn: conn} do
    mutation = """
      mutation {
        uploadImage(images: ["img"]){
          fileName
          contentHash
          imageUrl
          imageUrlW400
        }
      }
    """

    upload = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: "Screenshot 2026-12-07 #1.PNG",
      path: @test_file_path
    }

    result =
      conn
      |> post("/graphql", %{"query" => mutation, "img" => upload})

    [image_data] = json_response(result, 200)["data"]["uploadImage"]

    assert String.ends_with?(image_data["fileName"], "_Screenshot-2026-12-07-1.png")
    assert String.ends_with?(image_data["imageUrl"], "_Screenshot-2026-12-07-1.png")
    refute image_data["imageUrl"] =~ ~r/[\s#%]/
    assert image_data["imageUrlW400"] != nil
    assert File.read!(image_data["imageUrl"]) == File.read!(@test_file_path)

    assert %PostImage{} = Repo.get_by(PostImage, image_url: image_data["imageUrl"])
  end

  test "upload of file with not supported extension fails", %{conn: conn} do
    mutation = """
      mutation {
        uploadImage(images: ["img"]){
          fileName
          contentHash,
          imageUrl,
          error
        }
      }
    """

    upload = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: @invalid_test_file_name,
      path: @invalid_test_file_path
    }

    result =
      conn
      |> post("/graphql", %{"query" => mutation, "img" => upload})

    [image_data] = json_response(result, 200)["data"]["uploadImage"]

    assert image_data["error"] != nil
    assert String.ends_with?(image_data["fileName"], @invalid_test_file_name)
    assert image_data["imageUrl"] == nil
    assert image_data["contentHash"] == nil
  end

  test "upload of one valid and one invalid image", %{conn: conn} do
    mutation = """
      mutation {
        uploadImage(images: ["img1", "img2"]){
          fileName
          contentHash,
          imageUrl,
          error
        }
      }
    """

    upload1 = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: @invalid_test_file_name,
      path: @invalid_test_file_path
    }

    upload2 = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: @test_file_name,
      path: @test_file_path
    }

    result =
      conn
      |> post("/graphql", %{"query" => mutation, "img1" => upload1, "img2" => upload2})

    [image1, image2] = json_response(result, 200)["data"]["uploadImage"]

    assert image1["error"] != nil
    assert image2["error"] == nil

    assert String.ends_with?(image1["fileName"], @invalid_test_file_name)
    assert String.ends_with?(image2["fileName"], @test_file_name)

    assert image1["contentHash"] == nil
    assert image2["contentHash"] == @test_file_hash

    assert image1["imageUrl"] == nil
    assert image2["imageUrl"] != nil
  end

  test "upload metadata is correctly stored in postgres", %{conn: conn} do
    mutation = """
      mutation {
        uploadImage(images: ["img"]){
          fileName
          contentHash,
          imageUrl,
          error
        }
      }
    """

    upload = %Plug.Upload{
      content_type: "application/octet-stream",
      filename: @test_file_name,
      path: @test_file_path
    }

    result =
      conn
      |> post("/graphql", %{"query" => mutation, "img" => upload})

    [image_data] = json_response(result, 200)["data"]["uploadImage"]
    image_url = image_data["imageUrl"]

    image_meta_data = Repo.one(PostImage, image_url: image_url)

    assert image_meta_data.image_url == image_url
    assert String.ends_with?(image_meta_data.file_name, @test_file_name)
    assert image_meta_data.content_hash == @test_file_hash
    assert image_meta_data.hash_algorithm == @test_file_hash_algorithm
  end
end
