defmodule Drayages.Workers.BatchTest do
  # async: false: the tests set `config :drayages`.
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Drayages.TestRepo

  alias Drayages.MemoryStore
  alias Drayages.Workers.Batch

  defmodule Stopper do
    @moduledoc "An operation whose batch is stopped while it is being changed."
    use Drayages.Operation

    @impl true
    def key, do: "test.stopper"

    @impl true
    def words(_params),
      do: %{doing: "Stopping", done: "stopped", noun: "row", plural: "rows", tail: ""}

    @impl true
    def subject(context), do: "stopper:" <> context["list"]

    @impl true
    def limits, do: %{inline: 1, batch: 2, stagger_s: 1, later_s: 1}

    @impl true
    def matching(_context, _filter, _actor, _limit), do: []

    @impl true
    def perform(ids, _params, context, actor) do
      {:ok, _} = Drayages.stop(Drayages.active(subject(context)), actor)
      Map.new(ids, &{&1, :ok})
    end
  end

  defmodule Raiser do
    @moduledoc "An operation whose batch raises on any id that begins with `boom`."
    use Drayages.Operation

    @impl true
    def key, do: "test.raiser"

    @impl true
    def words(_params),
      do: %{doing: "Touching", done: "touched", noun: "row", plural: "rows", tail: ""}

    @impl true
    def subject(context), do: "raiser:" <> context["list"]

    @impl true
    def limits, do: %{inline: 1, batch: 2, stagger_s: 1, later_s: 1}

    @impl true
    def matching(_context, _filter, _actor, _limit), do: []

    @impl true
    def perform(ids, _params, _context, _actor) do
      if Enum.any?(ids, &String.starts_with?(&1, "boom")), do: raise("boom")
      Map.new(ids, &{&1, :ok})
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Drayages.TestRepo)
    start_supervised!(MemoryStore)
    registered(%{})

    on_exit(fn ->
      Application.delete_env(:drayages, :operations)
      Application.delete_env(:drayages, :limits)
    end)

    owner = "person-1"

    %{
      owner: owner,
      context: %{"list" => "batch#{System.unique_integer([:positive])}"}
    }
  end

  defp registered(limits) do
    Application.put_env(:drayages, :operations, %{
      "fake.touch" => Drayages.Fake,
      "test.stopper" => Stopper,
      "test.raiser" => Raiser
    })

    Application.put_env(:drayages, :limits, limits)
  end

  defp start(c, ids, operation \\ Drayages.Fake) do
    {:started, run} = Drayages.start(operation, {:ids, ids}, %{}, c.context, c.owner)
    run
  end

  defp step(run), do: perform_job(Batch, %{"run_id" => run.id})

  # Every answer of the run's job, one batch per execution, until it ends.
  defp answers(run, acc \\ []) do
    case step(run) do
      {:snooze, _} = snooze -> answers(run, [snooze | acc])
      :ok -> Enum.reverse([:ok | acc])
    end
  end

  defp reread(run), do: MemoryStore.get(run.id)

  test "seven rows over a limit of five go two at a time, the row not ready on its second try",
       c do
    run = start(c, ~w(ok1 ok2 ok3 no1 gone1 later1 ok4))

    assert answers(run) == [{:snooze, 1}, {:snooze, 1}, {:snooze, 1}, {:snooze, 1}, :ok]

    assert %{
             status: :finished,
             total: 7,
             done: 5,
             failed: 1,
             gone: 1,
             batches: 5,
             ids: [],
             later: [],
             errors: ["no1 was refused."]
           } = run = reread(run)

    assert %DateTime{} = run.started_at
    assert %DateTime{} = run.finished_at
  end

  test "the job waits the stagger between batches and later_s before trying a row again", c do
    registered(%{stagger_s: 7, later_s: 9})
    run = start(c, ~w(ok1 ok2 ok3 no1 gone1 later1 ok4))

    assert [{:snooze, 7}, {:snooze, 7}, {:snooze, 7}, {:snooze, 9}, :ok] = answers(run)
  end

  test "a row still not ready after ten tries in which nothing moved is given up", c do
    run = start(c, ~w(ok1 ok2 ok3 ok4 later1 never1))

    for _ <- 1..3, do: assert({:snooze, 1} = step(run))

    assert %{position: 6, later: ["later1", "never1"]} = reread(run)

    # later1 is changed on its second try; never1 waits again.
    assert {:snooze, 1} = step(run)
    assert %{later: ["never1"], stalled: 0, done: 5} = reread(run)

    for _ <- 1..9, do: assert({:snooze, 1} = step(run))
    assert %{status: :running, stalled: 9} = reread(run)

    assert :ok = step(run)

    assert %{
             status: :finished,
             done: 5,
             failed: 1,
             batches: 14,
             later: [],
             errors: ["never1 is not ready."]
           } = reread(run)
  end

  test "a run described while rows wait says how many will be tried again", c do
    run = start(c, ~w(ok1 ok2 ok3 no1 gone1 later1 ok4))
    for _ <- 1..4, do: step(run)

    assert Drayages.describe(reread(run)).sentence ==
             "Touching 7 rows: 6 so far. 1 will be tried again."
  end

  test "a stopped run's job ends without changing anything", c do
    run = start(c, ~w(ok1 ok2 ok3 ok4 ok5 ok6))
    {:ok, _} = Drayages.stop(run, c.owner)

    assert :ok = step(run)
    assert %{status: :stopped, done: 0, batches: 0} = reread(run)
  end

  test "a stop made while a batch is being changed wins over the batch's write", c do
    run = start(c, ~w(a b c), Stopper)

    assert :ok = step(run)
    assert %{status: :stopped, done: 0, batches: 0, position: 0} = reread(run)
  end

  test "a run whose operation is no longer registered fails", c do
    run = start(c, ~w(ok1 ok2 ok3 ok4 ok5 ok6))
    Application.put_env(:drayages, :operations, %{})

    assert :ok = step(run)
    assert %{status: :failed, ids: []} = reread(run)
  end

  describe "a batch that raises" do
    setup c do
      run = start(c, ~w(ok1 ok2 boom1 boom2), Raiser)
      assert {:snooze, 1} = step(run)
      %{run: run}
    end

    test "on an attempt that is not the last leaves its run running", c do
      assert_raise RuntimeError, "boom", fn ->
        perform_job(Batch, %{"run_id" => c.run.id}, attempt: 1, max_attempts: 3)
      end

      assert %{status: :running, done: 2, position: 2} = reread(c.run)
    end

    test "on its last attempt fails its run, and its list takes another change", c do
      assert_raise RuntimeError, "boom", fn ->
        perform_job(Batch, %{"run_id" => c.run.id}, attempt: 3, max_attempts: 3)
      end

      assert %{status: :failed, done: 2, ids: [], later: []} = failed = reread(c.run)

      assert Drayages.describe(failed).sentence ==
               "This stopped before it was done. 2 of 4 rows touched. Start it again for the rest."

      assert {:started, _} = Drayages.start(Raiser, {:ids, ~w(ok1 ok2)}, %{}, c.context, c.owner)
    end
  end

  test "a run that no longer exists ends its job" do
    assert :ok = perform_job(Batch, %{"run_id" => Ecto.UUID.generate()})
  end
end
