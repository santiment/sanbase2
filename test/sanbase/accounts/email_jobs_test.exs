defmodule Sanbase.Accounts.EmailJobsTest do
  # Not async: the test changes the CONTAINER_TYPE env var
  use Sanbase.DataCase, async: false
  use Oban.Testing, repo: Sanbase.Repo

  import Sanbase.Factory

  alias Sanbase.Accounts.EmailJobs

  test "on a scrapers pod the email job is inserted through the scrapers Oban instance" do
    # Scrapers pods do not run :oban_web
    System.put_env("CONTAINER_TYPE", "scrapers")
    on_exit(fn -> System.delete_env("CONTAINER_TYPE") end)

    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:oban, :engine, :insert_job, :stop],
      fn _event, _measurements, %{conf: conf, job: job}, _config ->
        if job.worker == inspect(Sanbase.Mailer),
          do: send(test_pid, {:inserted_via, conf.name, job.args})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    user = insert(:user)

    assert {:ok, _job} = EmailJobs.add_email_job(user.id, "some-template", %{name: "Lido"})

    user_id = user.id
    assert_receive {:inserted_via, :oban_scrapers, %{user_id: ^user_id}}
    assert_enqueued(worker: Sanbase.Mailer, args: %{user_id: user.id})
  end
end
