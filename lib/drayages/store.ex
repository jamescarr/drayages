defmodule Drayages.Store do
  @moduledoc "Where the host keeps runs. `Drayages` reads a run's fields with `run.field`, so a struct or a map does."

  @type status :: :queued | :running | :finished | :stopped | :failed
  @type run :: %{
          required(:id) => String.t(),
          required(:status) => status(),
          required(:operation) => String.t(),
          required(:subject) => String.t(),
          required(:params) => map(),
          required(:context) => map(),
          required(:ids) => [String.t()],
          required(:later) => [String.t()],
          required(:position) => non_neg_integer(),
          required(:stalled) => non_neg_integer(),
          required(:batches) => non_neg_integer(),
          required(:total) => non_neg_integer(),
          required(:done) => non_neg_integer(),
          required(:failed) => non_neg_integer(),
          required(:gone) => non_neg_integer(),
          required(:errors) => [String.t()],
          required(:started_at) => DateTime.t() | nil,
          optional(atom()) => term()
        }

  @doc "Creates a queued run from `attrs` (`operation subject params context ids total`) for `actor` and calls `enqueue.(run)` in the same transaction. At most one queued or running run per subject."
  @callback record(attrs :: map(), actor :: term(), enqueue :: (run() -> :ok | {:error, term()})) ::
              {:ok, run()} | {:error, :one_active | :not_allowed}

  @callback get(id :: String.t()) :: run() | nil

  @doc "Writes `attrs` only while the run is queued or running (`:in_progress`) or only once it has ended (`:ended`); `:stale` otherwise."
  @callback write(run(), attrs :: map(), only_while :: :in_progress | :ended) ::
              {:ok, run()} | :stale

  @doc "The queued or running run of a subject."
  @callback active(subject :: String.t()) :: run() | nil

  @doc "A subject's queued or running run, else its newest ended run with no `dismissed_at`."
  @callback latest(subject :: String.t()) :: run() | nil

  @doc "The queued or running runs last written before `before`."
  @callback quiet(before :: DateTime.t()) :: [run()]

  @doc "The actor a run's batches are performed as; `:error` when they are gone."
  @callback actor(run()) :: {:ok, term()} | :error

  @callback may_end?(run(), actor :: term()) :: boolean()

  @doc "Told when a run ends finished or failed and its operation names a page."
  @callback ended(run(), notice :: %{title: String.t(), body: String.t() | nil, url: String.t()}) ::
              term()
end
