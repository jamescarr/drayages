defmodule Drayages.Workers.FailStalledTest do
  # async: false: the tests set `config :drayages`.
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Drayages.TestRepo

  import Ecto.Query

  alias Drayages.MemoryStore
  alias Drayages.TestRepo
  alias Drayages.Workers.Batch
  alias Drayages.Workers.FailStalled

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)
    start_supervised!(MemoryStore)
    Application.put_env(:drayages, :operations, %{"fake.touch" => Drayages.Fake})

    on_exit(fn ->
      Application.delete_env(:drayages, :operations)
      Application.delete_env(:drayages, :limits)
    end)

    %{owner: "person-1"}
  end

  defp context(list), do: %{"list" => list}

  defp list, do: "stalled#{System.unique_integer([:positive])}"

  # A run 600 rows into 1,240, last written `minutes_ago`.
  defp seeded(c, minutes_ago) do
    list = list()
    old = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)

    MemoryStore.seed(%{
      operation: "fake.touch",
      subject: "fake:" <> list,
      context: context(list),
      status: :running,
      total: 1240,
      done: 600,
      position: 600,
      ids: ~w(ok1 ok2),
      requested_by: c.owner,
      updated_at: old,
      inserted_at: old
    })
  end

  defp reread(run), do: MemoryStore.get(run.id)

  test "a run left running with no job is failed, and its list takes another change", c do
    run = seeded(c, 11)

    assert :ok = perform_job(FailStalled, %{})

    failed = reread(run)
    assert %{status: :failed, ids: [], later: [], finished_at: %DateTime{}} = failed

    assert Drayages.describe(failed).sentence ==
             "This stopped before it was done. 600 of 1,240 rows touched. Start it again for the rest."

    assert Drayages.active(run.subject) == nil

    assert {:started, _} =
             Drayages.start(
               Drayages.Fake,
               {:ids, ~w(ok1 ok2 ok3 ok4 ok5 ok6)},
               %{},
               run.context,
               c.owner
             )
  end

  test "a queued run whose job was discarded is failed", c do
    {:started, run} =
      Drayages.start(
        Drayages.Fake,
        {:ids, ~w(ok1 ok2 ok3 ok4 ok5 ok6)},
        %{},
        context(list()),
        c.owner
      )

    TestRepo.update_all(
      from(job in Oban.Job, where: fragment("?->>'run_id' = ?", job.args, ^run.id)),
      set: [state: "discarded"]
    )

    MemoryStore.seed(%{run | updated_at: DateTime.add(DateTime.utc_now(), -11, :minute)})

    assert :ok = perform_job(FailStalled, %{})
    assert reread(run).status == :failed
  end

  test "a run whose job is waiting for its next batch is left", c do
    run = seeded(c, 11)
    Oban.insert!(Batch.new(%{"run_id" => run.id}, schedule_in: 60))

    assert :ok = perform_job(FailStalled, %{})
    assert %{status: :running, done: 600} = reread(run)
  end

  test "a run that moved a minute ago is left", c do
    run = seeded(c, 1)

    assert :ok = perform_job(FailStalled, %{})
    assert %{status: :running} = reread(run)
  end
end
