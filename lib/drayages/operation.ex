defmodule Drayages.Operation do
  @moduledoc """
  A change to many rows of one list, as `Drayages` runs it: the list says
  what a row is and how one batch of them is changed; `Drayages` finds the
  rows, hands them over a batch at a time, counts what happened and says it in
  one sentence.

  `use Drayages.Operation` declares the behaviour and gives the defaults
  marked below.

    * `key/0`: the operation's name, `"files.move"`.
    * `words/1`: how its sentences name what it does, for its params:
      `%{doing: "Moving", done: "moved", noun: "file", plural: "files", tail: " to Statements"}`
      (`tail` is `""` when there is none).
    * `subject/1`: the list a change belongs to, `"files:<business id>"`. One
      change at a time per subject.
    * `check/3`: asked once, before anything is changed; `{:error, sentence}`
      stops the change. Default `:ok`.
    * `matching/4`: the ids of the rows a filter names that the actor may read,
      at most `limit` of them.
    * `perform/4`: one batch. It reads the rows itself, within the context (a
      business, a person) and as the actor, so the policies decide at the time
      of the batch. Each id it found is answered `:ok`, `{:error, sentence}`
      (not changed, and why), or `{:later, sentence}` (cannot be changed now and
      may be soon); an id it did not find is left out of the map and counts as
      no longer there.
    * `limits/0`: how many rows are changed in the request, how many make a
      batch, and the seconds between batches and before a row is tried again.
      Default `%{inline: 100, batch: 10, stagger_s: 2, later_s: 30}`.
    * `url/1`: the page a notice about a change opens; nil sends none. Default
      nil.

  Params, context and ids are JSON: string keys, strings, numbers, booleans and
  nil, since they may cross into a job.
  """

  @typedoc "How an operation's sentences name what it does."
  @type words :: %{
          doing: String.t(),
          done: String.t(),
          noun: String.t(),
          plural: String.t(),
          tail: String.t()
        }

  @typedoc "How many rows go in the request and in a batch, and the pauses between batches."
  @type limits :: %{
          inline: pos_integer(),
          batch: pos_integer(),
          stagger_s: pos_integer(),
          later_s: pos_integer()
        }

  @type id :: String.t()
  @type outcome :: :ok | {:error, String.t()} | {:later, String.t()}

  @callback key() :: String.t()
  @callback words(params :: map()) :: words()
  @callback subject(context :: map()) :: String.t()
  @callback check(params :: map(), context :: map(), actor :: term()) ::
              :ok | {:error, String.t()}
  @callback matching(context :: map(), filter :: map(), actor :: term(), limit :: pos_integer()) ::
              [id()]
  @callback perform(ids :: [id()], params :: map(), context :: map(), actor :: term()) ::
              %{optional(id()) => outcome()}
  @callback limits() :: limits()
  @callback url(context :: map()) :: String.t() | nil

  defmacro __using__(_opts) do
    quote do
      @behaviour Drayages.Operation

      @impl Drayages.Operation
      def check(_params, _context, _actor), do: :ok

      @impl Drayages.Operation
      def limits, do: %{inline: 100, batch: 10, stagger_s: 2, later_s: 30}

      @impl Drayages.Operation
      def url(_context), do: nil

      defoverridable check: 3, limits: 0, url: 1
    end
  end
end
