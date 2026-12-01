defmodule SanbaseWeb.Graphql.PrivacyPolicyAccessTest do
  use SanbaseWeb.ConnCase, async: false

  alias Sanbase.Accounts.User
  alias Sanbase.Repo

  import SanbaseWeb.Graphql.TestHelpers
  import Mock

  setup do
    Sanbase.MimicHelpers.stub_mocks([
      {Sanbase.TemplateMailer, [], [send: fn _, _, _ -> {:ok, :email_sent} end]}
    ])

    user =
      %User{salt: User.generate_salt()}
      |> Repo.insert!()

    conn = setup_jwt_auth(build_conn(), user)

    {:ok, conn: conn}
  end

  test "access is restricted when privacy policy is not accepted", %{conn: conn} do
    new_email = "test@test.test"

    mutation = """
    mutation {
      changeEmail(email: "#{new_email}") {
        success
      }
    }
    """

    result =
      conn
      |> post("/graphql", mutation_skeleton(mutation))

    [errors] = json_response(result, 200)["errors"]

    assert errors["message"] =~ "Access denied"
    assert errors["message"] =~ "Accept the privacy policy to activate your account"
  end

  test "access is regained after accepting the privacy policy", %{conn: conn} do
    # First update the terms and conditions
    update_mutation = """
    mutation {
      updateTermsAndConditions(
        privacyPolicyAccepted: true,
        marketingAccepted: false){
          id,
          privacyPolicyAccepted
        }
    }
    """

    conn |> post("/graphql", mutation_skeleton(update_mutation))

    # Try to change the email now
    new_email = "test@test.test"

    mutation = """
    mutation {
      changeEmail(email: "#{new_email}") {
        success
      }
    }
    """

    result =
      conn
      |> post("/graphql", mutation_skeleton(mutation))

    assert json_response(result, 200)["data"]["changeEmail"]["success"] == true
  end

  test "can update only a single privacy policy", %{conn: conn} do
    # Accept the privacy policy
    update_mutation1 = """
    mutation {
      updateTermsAndConditions(
        privacyPolicyAccepted: true){
          id
        }
    }
    """

    conn |> post("/graphql", mutation_skeleton(update_mutation1))

    # Update the marketing policy, privacy policy will stay `true`
    update_mutation2 = """
    mutation {
      updateTermsAndConditions(
        marketingAccepted: true){
          id
        }
    }
    """

    conn |> post("/graphql", mutation_skeleton(update_mutation2))

    # Try to change the email now
    new_email = "test3@test.test"

    mutation = """
    mutation {
      changeEmail(email: "#{new_email}") {
        success
      }
    }
    """

    result =
      conn
      |> post("/graphql", mutation_skeleton(mutation))

    assert json_response(result, 200)["data"]["changeEmail"]["success"] == true
  end

  test "update marketing accepted policy", %{conn: conn} do
    update_mutation = """
    mutation {
      updateTermsAndConditions(
        marketingAccepted: true){
          marketingAccepted
        }
    }
    """

    result = conn |> post("/graphql", mutation_skeleton(update_mutation))

    assert json_response(result, 200)["data"]["updateTermsAndConditions"]["marketingAccepted"] ==
             true
  end

  test "update private policy accepted", %{conn: conn} do
    update_mutation = """
    mutation {
      updateTermsAndConditions(
        privacyPolicyAccepted: true){
          privacyPolicyAccepted
        }
    }
    """

    result = conn |> post("/graphql", mutation_skeleton(update_mutation))

    assert json_response(result, 200)["data"]["updateTermsAndConditions"]["privacyPolicyAccepted"] ==
             true
  end

  test "returns an error when the update fails with a non-changeset error", %{conn: conn} do
    update_mutation = """
    mutation {
      updateTermsAndConditions(privacyPolicyAccepted: true){
        privacyPolicyAccepted
      }
    }
    """

    with_mock Sanbase.Accounts, [:passthrough],
      update_terms_and_conditions: fn _user, _args -> {:error, :user_not_found} end do
      result = conn |> post("/graphql", mutation_skeleton(update_mutation))

      [error] = json_response(result, 200)["errors"]
      assert error["message"] == "Cannot update current user's terms and conditions"
    end
  end
end
