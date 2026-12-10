defmodule Sanbase.Utils.ObanInstance do
  @moduledoc ~s"""
  Insert Oban jobs through the Oban instance that runs on the current pod.

  Each pod type starts its own Oban instance: `:oban_web` on web pods,
  `:oban_scrapers` on scrapers pods and `:oban_admin` on admin pods. Calling
  `Oban.insert/2` with the name of an instance that does not run on the pod
  raises. Code that runs on several pod types, such as event bus subscribers,
  must insert through the local instance.

  All instances share the same `oban_jobs` table, and a job is executed by the
  instance that runs its queue, not by the one that inserted it. So a job for a
  web queue, such as `email_queue`, inserted on a scrapers pod is still executed
  by the web pods.
  """

  require Logger

  @instances %{
    "all" => :oban_web,
    "web" => :oban_web,
    "scrapers" => :oban_scrapers,
    "admin" => :oban_admin
  }

  @doc ~s"""
  The name of the Oban instance that runs on a pod of the given container type,
  or nil if that pod type runs no Oban instance.
  """
  @spec conf_name(String.t()) :: atom() | nil
  def conf_name(container_type \\ Sanbase.ApplicationUtils.container_type()) do
    Map.get(@instances, container_type)
  end

  @doc ~s"""
  Insert the job through the Oban instance of the current pod.
  """
  @spec insert(Oban.Job.changeset()) ::
          {:ok, Oban.Job.t()} | {:error, :no_oban_instance | term()}
  def insert(changeset) do
    case conf_name() do
      nil ->
        container_type = Sanbase.ApplicationUtils.container_type()
        Logger.error("[ObanInstance] No Oban instance runs on #{container_type} pods")
        {:error, :no_oban_instance}

      name ->
        Oban.insert(name, changeset)
    end
  end
end
