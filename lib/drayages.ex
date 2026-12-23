defmodule Drayages do
  @moduledoc """
  A change to many rows of a list at once: the rows a person ticked, or every
  row a filter names.

  The rule is the same for every list: find the rows (at most `max_items/0`),
  change them a batch at a time as the person who asked (so the host's policies
  decide for each batch), count what was changed, what was not and why, and what
  was no longer there, and say it in one sentence. What a row is and how one
  batch is changed is the list's `Drayages.Operation`.

      {:done, tally} = Drayages.start(Move, {:ids, ids}, params, context, user)
      Drayages.sentence(Move, params, tally)
      #=> "3 files moved to Statements."

  Up to the operation's `inline` limit the change is made in the request. Above
  it the change is recorded as a run and `start/5` answers `{:started, run}`:
  one job (`Drayages.Workers.Batch`) does a batch, waits the operation's stagger
  and does the next, so that readers and other people's requests get their turn.
  A row that cannot be changed yet (`{:later, sentence}`) is tried again every
  `later_s` once the others are done, and given up with its sentence after ten
  tries in which nothing moved. One run at a time per subject (a list); its
  starter, or whoever the store says may, can stop it. Every change of a run
  broadcasts `{:bulk_run, id}` on `topic/1` of its subject, and `describe/1` says
  how far it is. A run no job will finish is failed (`fail/1`): by its job when
  its last attempt raises, and by `Drayages.Workers.FailStalled` when the job is
  gone.

  A run that ends finished or failed, and whose operation names a page
  (`c:Drayages.Operation.url/1`), is handed to the store's `c:Drayages.Store.ended/2`
  with a notice: its sentence, the list it belongs to and its errors. A run
  someone stopped, and a change made in the request, tell nobody.

  The library owns no table. The host keeps its runs behind a `Drayages.Store`,
  and only `Drayages` writes them.

  ## Configuration

  All under `config :drayages`:

  | Key           | Meaning                                              | Default    |
  | ------------- | ---------------------------------------------------- | ---------- |
  | `:store`      | module implementing `Drayages.Store`                 | required   |
  | `:pubsub`     | `Phoenix.PubSub` server name                         | required   |
  | `:operations` | `%{key => module}` of `Drayages.Operation`s          | `%{}`      |
  | `:limits`     | map merged over every operation's `limits/0`         | `%{}`      |
  | `:queue`      | Oban queue of `Drayages.Workers.Batch` jobs          | `:drayages` |
  | `:oban`       | Oban instance name                                   | `Oban`     |
  """

  alias Drayages.Operation
  alias Drayages.Workers.Batch

  @max_items 10_000
  @most_errors 5
  @in_progress [:queued, :running]
  # A run whose rows to try again have not moved in this many batches in a row
  # gives them up.
  @stall_limit 10
  @not_allowed "You are not allowed to do that"

  @typedoc "The rows a change is asked for: ticked ids, or every row a filter names."
  @type scope :: {:ids, [term()]} | {:matching, map()}

  @typedoc "What a change did: `errors` holds its first five distinct sentences, in order."
  @type tally :: %{
          total: non_neg_integer(),
          done: non_neg_integer(),
          failed: non_neg_integer(),
          gone: non_neg_integer(),
          errors: [String.t()]
        }

  @typedoc "How far a run is, in words and numbers, for a page."
  @type description :: %{
          running?: boolean(),
          sentence: String.t(),
          errors: [String.t()],
          done: non_neg_integer(),
          of: non_neg_integer()
        }

  @doc "The configured operations by key."
  @spec operations() :: %{String.t() => module()}
  def operations, do: Application.get_env(:drayages, :operations, %{})

  @doc "An operation's limits, merged with the configured ones."
  @spec limits(module()) :: Operation.limits()
  def limits(operation),
    do: Map.merge(operation.limits(), Application.get_env(:drayages, :limits, %{}))

  @doc false
  def store, do: Application.fetch_env!(:drayages, :store)

  @doc "The most rows one change covers."
  @spec max_items() :: pos_integer()
  def max_items, do: @max_items

  @doc """
  Changes the rows `scope` names with `operation`, as `actor`, and answers what
  happened: `{:done, tally}` when the change was made in the request (at most
  the operation's `inline` limit of rows), `{:started, run}` when it runs in the
  background. Nothing is changed when the operation's `check/3` refuses, when
  nothing is selected, when more than `max_items/0` rows are, when a change in
  the background is asked by anyone but a person, or when another change to the
  same list is still under way.
  """
  @spec start(module(), scope(), map(), map(), term()) ::
          {:done, tally()} | {:started, Drayages.Store.run()} | {:error, String.t()}
  def start(operation, scope, params, context, actor) do
    with :ok <- operation.check(params, context, actor),
         {:ok, ids} <- ids(operation, scope, params, context, actor) do
      if length(ids) <= limits(operation).inline,
        do: {:done, perform(operation, ids, params, context, actor)},
        else: record(operation, ids, params, context, actor)
    end
  end

  @doc """
  What a change did, in one sentence: "3 files moved to Statements.", or
  "1,236 of 1,240 files deleted. 3 were not: … 1 was no longer there."
  """
  @spec sentence(module(), map(), tally()) :: String.t()
  def sentence(operation, params, tally),
    do: head(operation.words(params), tally) <> refused(tally) <> gone(tally)

  @doc ~S|A number of rows in words: "1 file", "1,240 files".|
  @spec counted(non_neg_integer(), Operation.words()) :: String.t()
  def counted(1, words), do: "1 #{words.noun}"
  def counted(n, words), do: "#{grouped(n)} #{words.plural}"

  @doc """
  One batch of a run, as `Drayages.Workers.Batch` asks for it: the next
  ids from the run's position, or, once those are done, the first of the ids to
  try again. Answers `{:more, seconds}` to wait before the next batch, or
  `:ended` when the run has ended (or had already: a stopped run's batch changes
  nothing). A run whose operation is no longer registered, or whose person is
  gone, ends `:failed`.
  """
  @spec batch(Ecto.UUID.t()) :: {:more, pos_integer()} | :ended
  def batch(run_id) do
    case store().get(run_id) do
      %{status: status} = run when status in @in_progress ->
        with {:ok, operation} <- Map.fetch(operations(), run.operation),
             {:ok, person} <- store().actor(run) do
          work(run, operation, person)
        else
          _unknown_operation_or_person_gone ->
            close(run, :failed)
            :ended
        end

      _ended_or_gone ->
        :ended
    end
  end

  @doc """
  Stops a run that is queued or running: what is already done stays done. Allowed
  to the person who started it and to an owner or admin of its organization.
  """
  @spec stop(Drayages.Store.run(), term()) :: {:ok, Drayages.Store.run()} | {:error, String.t()}
  def stop(run, actor) do
    if store().may_end?(run, actor),
      do: {:ok, close(run, :stopped) || store().get(run.id)},
      else: {:error, @not_allowed}
  end

  @doc """
  Puts an ended run away, so `latest/1` no longer offers it. Allowed to the same
  people as `stop/2`; a run that is still under way is left as it is.
  """
  @spec dismiss(Drayages.Store.run(), term()) ::
          {:ok, Drayages.Store.run()} | {:error, String.t()}
  def dismiss(run, actor) do
    if store().may_end?(run, actor) do
      case store().write(run, %{dismissed_at: DateTime.utc_now()}, :ended) do
        {:ok, run} -> {:ok, tell(run)}
        :stale -> {:ok, store().get(run.id)}
      end
    else
      {:error, @not_allowed}
    end
  end

  @doc """
  Fails a run that is still queued or running, because no job will finish it:
  what is already done stays done, its ids are let go and its list can take
  another change, and its starter is told. A run that has ended is left as it
  ended.
  """
  @spec fail(Drayages.Store.run()) :: :ok
  def fail(run) do
    with %{} = failed <- close(run, :failed), do: notify(failed)
    :ok
  end

  @doc """
  The queued or running run of a subject, or nil. Read as the system: the page
  that asks has already checked that its reader may see the list. Its `ids` need
  not be read.
  """
  @spec active(String.t()) :: Drayages.Store.run() | nil
  def active(subject), do: store().active(subject)

  @doc """
  The run a list's page shows: its queued or running run, else its latest ended
  run that nobody has dismissed, or nil. Read as `active/1` is.
  """
  @spec latest(String.t()) :: Drayages.Store.run() | nil
  def latest(subject), do: store().latest(subject)

  @doc """
  How far a run is: "Touching 7 rows: 5 so far. 2 will be tried again." while
  it runs; once it has ended, what it did ("5 of 7 rows touched. 1 was not. 1
  was no longer there."), its errors listed apart, with "Stopped. " before it
  when someone stopped it, and "This stopped before it was done. " before it and
  " Start it again for the rest." after it when it failed.
  """
  @spec describe(Drayages.Store.run()) :: description()
  def describe(run) do
    w = run_words(run)
    handled = run.done + run.failed + run.gone

    if run.status in @in_progress do
      %{
        running?: true,
        sentence:
          "#{w.doing} #{counted(run.total, w)}#{w.tail}: #{grouped(handled)} so far." <>
            waiting(run.later),
        errors: [],
        done: handled,
        of: run.total
      }
    else
      said = head(w, run) <> not_done(run) <> gone(run)

      %{
        running?: false,
        sentence: ended(run.status, said),
        errors: run.errors,
        done: handled,
        of: run.total
      }
    end
  end

  @doc "The PubSub topic of a subject's runs: `{:bulk_run, id}` on every change."
  @spec topic(String.t()) :: String.t()
  def topic(subject), do: "bulk:" <> subject

  @doc "Subscribes the calling process to `topic/1` of `subject`."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(subject), do: Phoenix.PubSub.subscribe(pubsub(), topic(subject))

  defp ids(operation, scope, params, context, actor) do
    ids =
      case scope do
        {:ids, ids} -> ids
        {:matching, filter} -> operation.matching(context, filter, actor, @max_items + 1)
      end
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    cond do
      ids == [] ->
        {:error, "Nothing is selected."}

      length(ids) > @max_items ->
        max = grouped(@max_items)

        {:error,
         "That is more than #{max} #{operation.words(params).plural}. " <>
           "At most #{max} are changed at a time: narrow the list with a search or a filter."}

      true ->
        {:ok, ids}
    end
  end

  defp perform(operation, ids, params, context, actor) do
    tally = %{total: length(ids), done: 0, failed: 0, gone: 0, errors: []}

    ids
    |> Enum.chunk_every(limits(operation).batch)
    |> Enum.reduce(tally, fn chunk, tally ->
      answers = operation.perform(chunk, params, context, actor)
      Enum.reduce(chunk, tally, &add(Map.fetch(answers, &1), &2))
    end)
  end

  defp add({:ok, :ok}, tally), do: %{tally | done: tally.done + 1}

  defp add({:ok, {kind, sentence}}, tally) when kind in [:error, :later],
    do: %{tally | failed: tally.failed + 1, errors: note(tally.errors, sentence)}

  defp add(:error, tally), do: %{tally | gone: tally.gone + 1}

  # Records the run and its job in one transaction: the job exists exactly when
  # the run does.
  defp record(operation, ids, params, context, actor) do
    attrs = %{
      operation: operation.key(),
      subject: operation.subject(context),
      params: params,
      context: context,
      ids: ids,
      total: length(ids)
    }

    case store().record(attrs, actor, &enqueue/1) do
      {:ok, run} ->
        {:started, tell(run)}

      {:error, :one_active} ->
        {:error,
         "Another change to these #{operation.words(params).plural} is still under way. " <>
           "Wait for it to end, or stop it."}

      {:error, :not_allowed} ->
        {:error, @not_allowed}
    end
  end

  defp enqueue(run) do
    job =
      Batch.new(%{"run_id" => run.id}, queue: Application.get_env(:drayages, :queue, :drayages))

    case Oban.insert(Application.get_env(:drayages, :oban, Oban), job) do
      {:ok, _job} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp work(run, operation, person) do
    limits = limits(operation)
    first? = run.position < run.total

    slice =
      if first?,
        do: Enum.slice(run.ids, run.position, limits.batch),
        else: Enum.take(run.later, limits.batch)

    # Outside any transaction of the run's: an operation opens the ones it needs.
    answers = operation.perform(slice, run.params, run.context, person)

    {counts, waiting} =
      Enum.reduce(slice, {Map.take(run, [:done, :failed, :gone, :errors]), []}, fn id, acc ->
        answer(Map.fetch(answers, id), id, acc)
      end)

    waiting = Enum.reverse(waiting)
    waiting_ids = Enum.map(waiting, &elem(&1, 0))
    moved? = length(waiting) < length(slice)

    {position, later, stalled} =
      if first?,
        do: {run.position + length(slice), run.later ++ waiting_ids, run.stalled},
        else:
          {run.position, Enum.drop(run.later, length(slice)) ++ waiting_ids,
           if(moved?, do: 0, else: run.stalled + 1)}

    ended? = (position >= run.total and later == []) or stalled >= @stall_limit
    now = DateTime.utc_now()

    attrs =
      counts
      |> Map.merge(%{
        status: :running,
        started_at: run.started_at || now,
        batches: run.batches + 1,
        position: position,
        later: later,
        stalled: stalled
      })
      |> then(&if(ended?, do: give_up(&1, waiting), else: &1))

    case store().write(run, attrs, :in_progress) do
      {:ok, run} ->
        tell(run)
        if ended?, do: notify(run)

        cond do
          ended? -> :ended
          position < run.total -> {:more, limits.stagger_s}
          true -> {:more, limits.later_s}
        end

      # Stopped while the batch was being changed: the stop wins.
      :stale ->
        :ended
    end
  end

  defp answer({:ok, :ok}, _id, {counts, waiting}),
    do: {%{counts | done: counts.done + 1}, waiting}

  defp answer({:ok, {:error, sentence}}, _id, {counts, waiting}),
    do: {%{counts | failed: counts.failed + 1, errors: note(counts.errors, sentence)}, waiting}

  defp answer({:ok, {:later, sentence}}, id, {counts, waiting}),
    do: {counts, [{id, sentence} | waiting]}

  defp answer(:error, _id, {counts, waiting}), do: {%{counts | gone: counts.gone + 1}, waiting}

  # The run ends: the ids still to try again count as not changed. A run keeps
  # ids, not sentences, so the sentences kept are those of this last batch's.
  defp give_up(attrs, waiting) do
    errors =
      Enum.reduce(waiting, attrs.errors, fn {_id, sentence}, errors -> note(errors, sentence) end)

    Map.merge(attrs, %{
      status: :finished,
      failed: attrs.failed + length(attrs.later),
      errors: errors,
      finished_at: DateTime.utc_now(),
      ids: [],
      later: []
    })
  end

  # Ends a run that is still queued or running; nil when it had ended already.
  defp close(run, status) do
    attrs = %{status: status, finished_at: DateTime.utc_now(), ids: [], later: []}

    case store().write(run, attrs, :in_progress) do
      {:ok, run} -> tell(run)
      :stale -> nil
    end
  end

  defp tell(run) do
    Phoenix.PubSub.broadcast(pubsub(), topic(run.subject), {:bulk_run, run.id})
    run
  end

  # Tells the store of an ended run, when its operation names a page.
  defp notify(run) do
    with {:ok, operation} <- Map.fetch(operations(), run.operation),
         url when is_binary(url) <- operation.url(run.context) do
      store().ended(run, %{title: describe(run).sentence, body: body(run), url: url})
    end
  end

  defp body(%{context: context, errors: errors}) do
    case Enum.reject([label(context["label"]) | errors], &is_nil/1) do
      [] -> nil
      lines -> Enum.join(lines, " ")
    end
  end

  defp label(label) when is_binary(label) and label != "", do: "In #{label}."
  defp label(_none), do: nil

  defp run_words(run) do
    case Map.fetch(operations(), run.operation) do
      {:ok, operation} -> operation.words(run.params)
      :error -> %{doing: "Changing", done: "changed", noun: "row", plural: "rows", tail: ""}
    end
  end

  defp head(w, %{total: total, done: done}) do
    if done == total,
      do: "#{counted(done, w)} #{w.done}#{w.tail}.",
      else: "#{grouped(done)} of #{counted(total, w)} #{w.done}#{w.tail}."
  end

  defp ended(:stopped, said), do: "Stopped. " <> said

  defp ended(:failed, said),
    do: "This stopped before it was done. " <> said <> " Start it again for the rest."

  defp ended(_finished, said), do: said

  defp waiting([]), do: ""
  defp waiting(later), do: " #{grouped(length(later))} will be tried again."

  defp note(errors, sentence) do
    if length(errors) < @most_errors and sentence not in errors,
      do: errors ++ [sentence],
      else: errors
  end

  defp refused(%{failed: 0}), do: ""

  defp refused(%{failed: failed, errors: errors}),
    do: " #{grouped(failed)} #{was(failed)} not: #{Enum.join(errors, " ")}"

  defp not_done(%{failed: 0}), do: ""
  defp not_done(%{failed: failed}), do: " #{grouped(failed)} #{was(failed)} not."

  defp gone(%{gone: 0}), do: ""
  defp gone(%{gone: gone}), do: " #{grouped(gone)} #{was(gone)} no longer there."

  defp was(1), do: "was"
  defp was(_), do: "were"

  defp grouped(n) when is_integer(n) and n >= 0 do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp pubsub, do: Application.fetch_env!(:drayages, :pubsub)
end
