# Drayages

Changes to many rows at once on Oban: in the request or in staggered batches, with retries, a tally and one sentence.

The rule is the same for every list: find the rows (at most 10,000), change them a batch at a time as the person who asked (so the host's policies decide for each batch), count what was changed, what was not and why, and what was no longer there, and say it in one sentence. What a row is and how one batch is changed is the list's `Drayages.Operation`.

Up to the operation's `inline` limit the change is made in the request. Above it the change is recorded as a run and `Drayages.start/5` answers `{:started, run}`: one Oban job (`Drayages.Workers.Batch`) does a batch, waits the operation's stagger and does the next. A row that cannot be changed yet is tried again once the others are done, and given up after ten tries in which nothing moved. One run at a time per list. A run no job will finish is failed, by its job when its last attempt raises and by `Drayages.Workers.FailStalled` when the job is gone.

The library owns no table. The host keeps its runs behind the `Drayages.Store` behaviour, so it keeps its own schema, policies and foreign keys.

## Installation

```elixir
def deps do
  [
    {:drayages, github: "jamescarr/drayages", tag: "v0.1.0"}
  ]
end
```

Oban's `Oban.Migration` tables must exist as usual. Add the batch queue to Oban's queues and `Drayages.Workers.FailStalled` to its crontab:

```elixir
config :my_app, Oban,
  queues: [drayages: 2],
  plugins: [
    {Oban.Plugins.Cron, crontab: [{"*/10 * * * *", Drayages.Workers.FailStalled}]}
  ]
```

## Configuration

All under `config :drayages`:

| Key           | Meaning                                      | Default     |
| ------------- | -------------------------------------------- | ----------- |
| `:store`      | module implementing `Drayages.Store`         | required    |
| `:pubsub`     | `Phoenix.PubSub` server name                 | required    |
| `:operations` | `%{key => module}` of `Drayages.Operation`s  | `%{}`       |
| `:limits`     | map merged over every operation's `limits/0` | `%{}`       |
| `:queue`      | Oban queue of `Workers.Batch` jobs           | `:drayages` |
| `:oban`       | Oban instance name                           | `Oban`      |

```elixir
config :drayages,
  store: MyApp.Runs,
  pubsub: MyApp.PubSub,
  operations: %{"files.move" => MyApp.Files.Move}
```

## Usage

An operation says what a row is and how a batch of them is changed:

```elixir
defmodule MyApp.Files.Move do
  use Drayages.Operation

  @impl true
  def key, do: "files.move"

  @impl true
  def words(params),
    do: %{doing: "Moving", done: "moved", noun: "file", plural: "files", tail: " to #{params["folder"]}"}

  @impl true
  def subject(context), do: "files:" <> context["business_id"]

  @impl true
  def matching(context, filter, actor, limit), do: MyApp.Files.ids(context, filter, actor, limit)

  @impl true
  def perform(ids, params, context, actor), do: MyApp.Files.move(ids, params, context, actor)
end
```

Then start a change:

```elixir
{:done, tally} = Drayages.start(MyApp.Files.Move, {:ids, ids}, params, context, user)
Drayages.sentence(MyApp.Files.Move, params, tally)
#=> "3 files moved to Statements."
```

`Drayages.Selection` holds the ticked rows of a list (some rows of the page, or every row that matches) and turns them into the scope `start/5` takes. A run in the background broadcasts `{:bulk_run, id}` on `Drayages.topic/1` of its subject after every change; `Drayages.describe/1` says how far it is.

## License

Apache-2.0
