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

### Range selection

`Drayages.Selection.update/3` takes a range when a row's event carries `"from"`, the id of the box used before it: every row of the page from that one to this one takes what the clicked row becomes, ticked when it was not ticked and unticked when it was. A `"from"` that is not an id of the page changes nothing more: the box flips its own row.

The library ships no JavaScript. In a LiveView the browser sends `"from"` through `LiveSocket`'s click metadata, which is merged into the event's params beside `phx-value-id`. Mark each row's box and give it the row's id (ids are strings):

```heex
<input
  type="checkbox"
  phx-click="select"
  phx-value-id={row.id}
  checked={Drayages.Selection.member?(@selected, row.id)}
  data-select-row
/>
```

In `app.js`, remember the box used last and send it while Shift is held:

```javascript
let lastBox = null
const selectFrom = (event, el) => {
  if (!el.hasAttribute("data-select-row")) return {}
  const from = event.shiftKey ? lastBox : null
  lastBox = el.getAttribute("phx-value-id")
  return from && from !== lastBox ? {from} : {}
}

const liveSocket = new LiveSocket("/live", Socket, {
  params: {_csrf_token: csrfToken},
  metadata: {click: selectFrom},
})
```

Shift and a click on a box, or Shift and Space, then sends `%{"id" => id, "from" => from}`, and one handler serves both a single row and a range:

```elixir
def handle_event("select", params, socket),
  do: {:noreply, update(socket, :selected, &Drayages.Selection.update(&1, params, page_ids(socket)))}
```

`page_ids/1` is the host's: the ids of the page shown, in the order the page lists them. That order decides what lies between two boxes.

## License

Apache-2.0
