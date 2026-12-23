# Drayages

Changes to many rows at once on Oban: in the request or in staggered batches, with retries, a tally and one sentence.

The rule is the same for every list: find the rows (at most 10,000), change them a batch at a time as the person who asked (so the host's policies decide for each batch), count what was changed, what was not and why, and what was no longer there, and say it in one sentence. What a row is and how one batch is changed is the list's `Drayages.Operation`.

Up to the operation's `inline` limit the change is made in the request. Above it the change is recorded as a run and `Drayages.start/5` answers `{:started, run}`: one Oban job (`Drayages.Workers.Batch`) does a batch, waits the operation's stagger and does the next. A row that cannot be changed yet is tried again once the others are done, and given up after ten tries in which nothing moved. One run at a time per list. A run no job will finish is failed, by its job when its last attempt raises and by `Drayages.Workers.FailStalled` when the job is gone.

The library owns no table. The host keeps its runs behind the `Drayages.Store` behaviour, so it keeps its own schema, policies and foreign keys.

## How it works

![Flowchart of Drayages.start/5. The change is checked and its rows are found, at most 10,000. If they fit the operation's inline limit they are changed in the request, a batch at a time, and the answer is {:done, tally}. Otherwise a run and its job are recorded in one transaction and the answer is {:started, run}: the job changes one batch, snoozes while rows are left, and the run finishes with a tally, a sentence and a notice.](docs/diagrams/how-it-works.png)

A run is one row in the host's store and one job in Oban, whatever the number of rows it covers. Between batches the job is snoozed, so it holds a slot of the queue only while a batch is being changed.

![The life of a run. Requested, queued, running and finished are its main phases. While rows are left the job is snoozed between batches. Rows answered {:later, sentence} are tried again after the others and given up after ten tries in a row in which nothing moved. A run someone stops ends stopped, and a run no job will finish ends failed.](docs/diagrams/run-lifecycle.png)

## Architecture

![Architecture. In the host app a list page calls Drayages.start/5, an operation finds and changes rows, and a run store keeps the runs. Drayages records runs through the store, enqueues one Workers.Batch job per run in Oban and broadcasts every change on Phoenix.PubSub, which the page listens to. Oban runs the job, which asks Drayages for one batch at a time. Workers.FailStalled fails the runs whose job is gone.](docs/diagrams/architecture.png)

The host writes the top row: the page that starts a change and shows how far it is, the operation and the store. Oban and Phoenix.PubSub are the ones it already runs.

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

## Example: moving files

Say that moving one file takes three calls to a storage service: copy it to the new folder, add the copy to the folder's index, delete the original. The index and the delete take many files in one call. The copy takes one. The service and its calls are made up for the example.

`MyApp.Files.Move.perform/4` is handed a batch of ten ids. It copies the ten files one call at a time, then indexes and deletes the ones that were copied with one call each: twelve calls for the batch, where a file at a time would take thirty.

![Sequence of one batch of a file move. Workers.Batch calls Drayages.batch/1, which hands ten ids to MyApp.Files.Move.perform/4. The operation calls POST /copy once for each of the ten files, then POST /index once and POST /delete once for the files that were copied, and answers an outcome for each id. Drayages writes the run and broadcasts, answers {:more, 2}, and the job snoozes for two seconds.](docs/diagrams/file-move-batch.png)

What the copy answers decides what `perform/4` answers for that file:

| The copy answers | `perform/4` answers | The file counts as |
| ---------------- | ------------------- | ------------------ |
| 200 | `:ok` | moved |
| 429 | `{:later, "Q3.pdf is waiting for the storage service."}` | tried again once the others are done |
| any other error | `{:error, "Q3.pdf could not be copied."}` | not moved, with that sentence |
| 404 | nothing: the id is left out of the map | no longer there |

A folder is moved by the same operation, with a filter in place of ticked ids:

```elixir
{:started, run} =
  Drayages.start(MyApp.Files.Move, {:matching, %{"folder" => "Inbox"}}, params, context, user)
```

`matching/4` answers the ids of the folder's files and the rest is the same. With the default limits (`inline: 100`, `batch: 10`, `stagger_s: 2`):

| Files  | Changed        | Batches | Copy calls | Index calls | Delete calls | Calls  | A file at a time |
| -----: | -------------- | ------: | ---------: | ----------: | -----------: | -----: | ---------------: |
| 3      | in the request | 1       | 3          | 1           | 1            | 5      | 9                |
| 100    | in the request | 10      | 100        | 10          | 10           | 120    | 300              |
| 1,240  | by a run       | 124     | 1,240      | 124         | 124          | 1,488  | 3,720            |
| 10,000 | by a run       | 1,000   | 10,000     | 1,000       | 1,000        | 12,000 | 30,000           |

The run of 1,240 files pauses 123 times, a little over four minutes in all. An operation whose bulk calls take more rows can raise `batch` in its `limits/0`.

### Many runs at once

<picture>
  <source srcset="docs/diagrams/runs-at-scale-still.png" media="(prefers-reduced-motion: reduce)">
  <img src="docs/diagrams/runs-at-scale.gif" alt="Four lists each start a change of 20 or 30 files. Each change becomes one job in an Oban queue with two slots. A job takes a slot, sends a batch of ten files through the storage service (copied one file at a time, then indexed and deleted in one call each) and snoozes for two seconds while another list's job takes the slot. Jobs that come due while both slots are busy wait their turn. Two files whose copy is put off go back to their list and are moved in a last, smaller batch. A second change to a list that already has a run under way is refused when it too would run in the background. Each list ends with all of its files moved.">
</picture>

- A run is one job. Its rows stay on the run, in the host's store, so a change to 10,000 rows adds one job to the queue.
- The queue's limit bounds the work: with `queues: [drayages: 2]`, two batches are changed at once on a node, whatever the number of runs.
- After every batch the job snoozes for `stagger_s` and its slot goes to a run that is due. Runs take turns, and readers and other people's requests get theirs.
- A list takes one run at a time. A second change to it that would also run in the background is refused in the request, with a sentence, so nothing queues behind a busy list. A change small enough for the request is made at once.
- A row answered `{:later, sentence}` goes to the back of its run. It is tried again every `later_s` once the others are done, and given up after ten tries in a row in which nothing moved.

The lists, the numbers of files and the seconds are the animation's, and so is an `inline` limit under 8 files, which makes every change drawn, the refused one of 8 included, a run. The two slots, the batch of ten and the two seconds of stagger are the values this README uses; the wait before a row is tried again is drawn as three seconds and is thirty by default.

## License

Apache-2.0
