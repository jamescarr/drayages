defmodule Drayages.Workers.Batch do
  @moduledoc """
  Works through a run, one batch per execution (`Drayages.batch/1`): after a
  batch it snoozes for the operation's stagger (or, once only rows to try again
  are left, its `later_s`) and does the next, until the run has ended.

  One job per run (unique on `run_id`), on the queue `:drayages` (`config :drayages,
  queue:` changes it), which the host sizes as it likes: its limit bounds how many
  batches run at once on a node whatever the number of runs. A deploy or a crash
  loses at most the batch under way, and a batch run twice is safe: the run's
  `position` moves only with the write that ends a batch, so a retried batch
  finds the rows it already changed changed, or gone.

  A batch that raises is tried again by Oban. When its last attempt raises, the
  job fails its run (`Drayages.fail/1`) before raising again, so Oban records
  the error and the page says "This stopped before it was done." A job killed
  outright runs no code: `Drayages.Workers.FailStalled` fails its run.
  """

  use Oban.Worker,
    queue: :drayages,
    max_attempts: 3,
    unique: [
      keys: [:run_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id}} = job) do
    case Drayages.batch(run_id) do
      {:more, seconds} -> {:snooze, seconds}
      :ended -> :ok
    end
  rescue
    error ->
      stacktrace = __STACKTRACE__
      # The job's own counts: every snooze raises its max_attempts by one.
      if job.attempt >= job.max_attempts, do: fail(run_id)
      reraise error, stacktrace
  end

  # The run as it is now; one that is gone has nothing to fail.
  defp fail(run_id) do
    with %{} = run <- Drayages.store().get(run_id), do: Drayages.fail(run)
  end
end
