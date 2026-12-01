defmodule SanbaseWeb.Graphql.EmailSubscribeApiTest do
  use SanbaseWeb.ConnCase, async: false

  import Mock
  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    Sanbase.MimicHelpers.stub_mocks([
      {Sanbase.TemplateMailer, [:passthrough],
       send: fn _, _, _ -> {:ok, %{"status" => "sent"}} end}
    ])

    {:ok, email: "test@example.com"}
  end

  test "verify email for newsletter subscription", context do
    mutation = verify_email_query(context.email)
    res = execute_mutation(context.conn, mutation, "verifyEmailNewsletter")

    assert res == true
  end

  test "verify email for newsletter is limited per recipient", context do
    assert execute_mutation(
             context.conn,
             verify_email_query(context.email),
             "verifyEmailNewsletter"
           )

    error_msg =
      execute_mutation_with_error(context.conn, verify_email_query(context.email))

    assert error_msg =~ "Too many requests"
  end

  test "verify email for newsletter is limited per recipient per day", context do
    # 5 tokens in the last 24h, none in the last minute: the daily cap applies.
    for minutes_ago <- [2, 30, 120, 600, 1200] do
      insert(:newsletter_token,
        email: String.upcase(context.email),
        email_token_generated_at:
          DateTime.utc_now()
          |> DateTime.add(-minutes_ago * 60, :second)
          |> DateTime.truncate(:second)
      )
    end

    error_msg =
      execute_mutation_with_error(context.conn, verify_email_query(context.email))

    assert error_msg =~ "Too many requests"
  end

  test "verify email for newsletter ignores tokens older than a day", context do
    for _ <- 1..5 do
      insert(:newsletter_token,
        email: context.email,
        email_token_generated_at:
          DateTime.utc_now() |> DateTime.add(-25 * 60 * 60, :second) |> DateTime.truncate(:second)
      )
    end

    assert execute_mutation(
             context.conn,
             verify_email_query(context.email),
             "verifyEmailNewsletter"
           )
  end

  test "verify email for newsletter is limited per IP", context do
    for i <- 1..5 do
      assert execute_mutation(
               context.conn,
               verify_email_query("limit#{i}@example.com"),
               "verifyEmailNewsletter"
             )
    end

    error_msg =
      execute_mutation_with_error(context.conn, verify_email_query("limit6@example.com"))

    assert error_msg =~ "Too many requests"
  end

  test "subscribe email to newsletter", context do
    nt = insert(:newsletter_token)

    mutation = subscribe_email_query(nt.token, nt.email)
    res = execute_mutation(context.conn, mutation, "subscribeEmailNewsletter")

    assert res == true
  end

  test "subscribing with an already used token returns an error", context do
    nt = insert(:newsletter_token)
    assert {:ok, _} = Sanbase.Email.NewsletterToken.verify_token(nt.email, nt.token)

    mutation = subscribe_email_query(nt.token, nt.email)
    error_msg = execute_mutation_with_error(context.conn, mutation)

    assert error_msg == "Verification token expired"
  end

  test "subscribing with an invalid token returns an error", context do
    nt = insert(:newsletter_token)

    mutation = subscribe_email_query("invalid-token", nt.email)
    error_msg = execute_mutation_with_error(context.conn, mutation)

    assert error_msg == "Verification token is not valid"
  end

  test "subscribing returns an error when the token cannot be marked as validated", context do
    nt = insert(:newsletter_token)

    with_mock Sanbase.Email.NewsletterToken, [:passthrough],
      verify_token: fn _, _ -> {:error, %Ecto.Changeset{}} end do
      mutation = subscribe_email_query(nt.token, nt.email)
      error_msg = execute_mutation_with_error(context.conn, mutation)

      assert error_msg == "Can't subscribe email: #{nt.email} to newsletter."
    end
  end

  defp verify_email_query(email) do
    """
    mutation {
      verifyEmailNewsletter(email:"#{email}")
    }
    """
  end

  defp subscribe_email_query(token, email) do
    """
    mutation {
      subscribeEmailNewsletter(token: "#{token}", email: "#{email}")
    }
    """
  end
end
