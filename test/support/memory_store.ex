defmodule Drayages.MemoryStore do
  @moduledoc false
  @behaviour Drayages.Store
  use Agent

  @in_progress [:queued, :running]
  @blank %{
    status: :queued,
    params: %{},
    context: %{},
    ids: [],
    later: [],
    position: 0,
    stalled: 0,
    batches: 0,
    total: 0,
    done: 0,
    failed: 0,
    gone: 0,
    errors: [],
    started_at: nil,
    finished_at: nil,
    dismissed_at: nil
  }

  def start_link(_opts),
    do: Agent.start_link(fn -> %{runs: %{}, notices: []} end, name: __MODULE__)

  # Puts a run as given; an `id` already there is overwritten.
  def seed(attrs) do
    now = DateTime.utc_now()

    run =
      @blank
      |> Map.merge(%{id: Ecto.UUID.generate(), inserted_at: now, updated_at: now})
      |> Map.merge(attrs)

    Agent.update(__MODULE__, &put_in(&1.runs[run.id], run))
    run
  end

  def notices, do: Agent.get(__MODULE__, &Enum.reverse(&1.notices))

  @impl true
  def record(attrs, actor, enqueue) when is_binary(actor) do
    if active(attrs.subject) do
      {:error, :one_active}
    else
      run = seed(Map.put(attrs, :requested_by, actor))
      :ok = enqueue.(run)
      {:ok, run}
    end
  end

  def record(_attrs, _actor, _enqueue), do: {:error, :not_allowed}

  @impl true
  def get(id), do: Agent.get(__MODULE__, & &1.runs[id])

  @impl true
  def write(run, attrs, only_while) do
    Agent.get_and_update(__MODULE__, fn state ->
      current = state.runs[run.id]

      if current && current.status in @in_progress == (only_while == :in_progress) do
        written = current |> Map.merge(attrs) |> Map.put(:updated_at, DateTime.utc_now())
        {{:ok, written}, put_in(state.runs[run.id], written)}
      else
        {:stale, state}
      end
    end)
  end

  @impl true
  def active(subject), do: Enum.find(newest(subject), &(&1.status in @in_progress))

  @impl true
  def latest(subject),
    do: Enum.find(newest(subject), &(&1.status in @in_progress or is_nil(&1.dismissed_at)))

  @impl true
  def quiet(before) do
    Agent.get(__MODULE__, fn state ->
      state.runs
      |> Map.values()
      |> Enum.filter(
        &(&1.status in @in_progress and DateTime.compare(&1.updated_at, before) == :lt)
      )
    end)
  end

  @impl true
  def actor(run), do: {:ok, run.requested_by}

  @impl true
  def may_end?(run, actor), do: run.requested_by == actor

  @impl true
  def ended(run, notice),
    do:
      Agent.update(
        __MODULE__,
        &update_in(&1.notices, fn notices -> [{run.id, notice} | notices] end)
      )

  defp newest(subject) do
    Agent.get(__MODULE__, fn state ->
      state.runs
      |> Map.values()
      |> Enum.filter(&(&1.subject == subject))
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
    end)
  end
end
