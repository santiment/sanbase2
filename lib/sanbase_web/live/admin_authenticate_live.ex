defmodule SanbaseWeb.AdminAuthenticateLive do
  use SanbaseWeb, :live_view

  alias Sanbase.Accounts.User

  require Logger

  # Captured at compile time. `Mix` is not available at runtime in releases, so
  # this can never be :dev/:test in a production build. Prevents passwordless
  # direct login from being enabled by a missing/incorrect DEPLOYMENT_ENVIRONMENT
  # runtime variable in production.
  @compile_env Mix.env()

  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Santiment | Admin Login",
       valid_email: false,
       error: nil,
       email: nil
     )}
  end

  def render(assigns) do
    ~H"""
    <div class="min-h-screen flex flex-col items-center py-6 px-4">
      <div class="items-center gap-6 w-full">
        <div class="card bg-base-100 border border-base-300 shadow p-6 max-w-md mx-auto">
          <form
            id="admin-authenticate-validate-email-form"
            class="space-y-4"
            phx-change="validate_email"
            phx-submit="login"
          >
            <div class="mb-8">
              <h3 class="text-3xl font-bold">Sign in</h3>
              <p class="text-base-content/60 text-sm mt-4 leading-relaxed">
                Sign in to your Santiment account and gain access to the Metric Registry
              </p>
            </div>

            <fieldset class="fieldset">
              <legend class="fieldset-legend">Email</legend>
              <input
                name="email"
                type="email"
                required
                class="input w-full"
                placeholder="Enter email"
                phx-debounce="200"
                value={@email}
              />
              <span :if={@error} class="text-error text-sm">
                Email must be a valid @santiment.net email address
              </span>
            </fieldset>

            <div class="!mt-8">
              <button
                type="submit"
                class={["btn w-full", if(@valid_email, do: "btn-primary", else: "btn-disabled")]}
                disabled={not @valid_email}
                phx-disable-with="Sending..."
              >
                Sign in
              </button>
            </div>
          </form>
        </div>
      </div>
    </div>
    """
  end

  def handle_event("validate_email", %{"email" => ""}, socket) do
    {:noreply, socket |> assign(valid_email: false, error: nil)}
  end

  def handle_event("validate_email", %{"email" => email}, socket) do
    email = String.trim(email)

    case String.split(email, "@") do
      [first_part, "santiment.net"] when byte_size(first_part) > 2 ->
        {:noreply, socket |> assign(valid_email: true, error: nil)}

      _ ->
        {:noreply, socket |> assign(valid_email: false, error: true)}
    end
  end

  def handle_event("login", %{"email" => email}, socket) do
    # Clear any stale flash (e.g. the "You must log in to access this page"
    # error set by the redirect that brought the user here) so only the
    # login result is shown.
    socket = clear_flash(socket)

    case login(email) do
      {:ok, :login_email_sent} ->
        {:noreply,
         socket
         |> assign(valid_email: true, error: nil, email: nil)
         |> put_flash(:info, "Login email sent. Please check your inbox.")}

      {:ok, :direct_login} ->
        {:noreply,
         socket
         |> assign(valid_email: true, error: nil, email: nil)
         |> push_navigate(to: ~p"/admin_auth/email_login?email=#{email}")}

      {:error, error} ->
        error_msg =
          """
          An error occurred while sending the login email. Please try again later.
          Error: #{inspect(error)}
          """

        Logger.error(error_msg)
        {:noreply, socket |> put_flash(:error, error_msg)}
    end
  end

  defp login(email) do
    # The compile-time env alone decides. Deployed envs run releases compiled
    # with MIX_ENV=prod, so they always use the email flow. Locally compiled
    # code always uses direct login -- checking the runtime deployment_env
    # here would only break local login when DEPLOYMENT_ENVIRONMENT is set to
    # a non-dev value (e.g. when testing stage-only features), because the
    # email flow can never work from localhost anyway.
    if @compile_env in [:dev, :test] do
      direct_login(email)
    else
      send_email_login(email)
    end
  end

  defp send_email_login(email) do
    with {:ok, %{first_login: first_login} = user} <- User.find_or_insert_by(:email, email, %{}),
         {:ok, user} <- User.Email.update_email_token(user),
         [_ | _] = host_parts <- get_origin_host_parts(),
         {:ok, _} <-
           User.Email.send_login_email(user, first_login, host_parts, %{is_admin_login: true}) do
      {:ok, :login_email_sent}
    end
  end

  defp direct_login(email) do
    case User.find_or_insert_by(:email, email, %{}) do
      {:ok, _user} -> {:ok, :direct_login}
      {:error, error} -> {:error, error}
    end
  end

  defp get_origin_host_parts() do
    admin_url = SanbaseWeb.Endpoint.admin_url()
    %URI{host: host} = URI.parse(admin_url)

    String.split(host, ".")
  end
end
