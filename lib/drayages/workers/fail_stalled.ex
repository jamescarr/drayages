defmodule Drayages.Workers.FailStalled do
  @moduledoc """
  Every ten minutes (an entry of the host's Oban crontab), fails the runs
  left `queued` or `running` that have not moved for ten minutes and have no
  `Drayages.Workers.Batch` job left that could go on: a job killed outright
  on its last attempt (a restart, a deploy) runs no code to say so, and its run
  would say "so far" for ever and keep its list from taking another change.

  A job that is waiting, snoozed between batches, executing or due a retry is
  one that could go on, so its run is left. A killed job stays `executing` until
  Oban's Lifeline rescues it and is retried while it has attempts left, so a run
  waits at most that long before it is finished or failed here.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  import Ecto.Query, only: [from: 2]

  alias Drayages.Workers.Batch

  @live_job_states ~w(available scheduled executing retryable)

  @impl Oban.Worker
  def perform(_job) do
    quiet_since = DateTime.add(DateTime.utc_now(), -10, :minute)

    quiet = Drayages.store().quiet(quiet_since)

    going_on = with_live_job(Enum.map(quiet, & &1.id))

    quiet
    |> Enum.reject(&MapSet.member?(going_on, &1.id))
    |> Enum.each(&Drayages.fail/1)
  end

  # The runs among `run_ids` that still have a job: one query for all of them.
  defp with_live_job([]), do: MapSet.new()

  defp with_live_job(run_ids) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == ^inspect(Batch) and job.state in @live_job_states and
            fragment("?->>'run_id'", job.args) in ^run_ids,
        select: fragment("?->>'run_id'", job.args)
      )

    MapSet.new(Oban.Repo.all(Oban.config(Application.get_env(:drayages, :oban, Oban)), query))
  end
end
