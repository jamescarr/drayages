defmodule Drayages.Fake do
  @moduledoc """
  A `Drayages.Operation` for tests and proofs only: it changes nothing and
  answers by the first letters of each id.

    * `ok…` is changed (`:ok`),
    * `no…` is refused: `{:error, "<id> was refused."}`,
    * `gone…` is left out of the answer, so it counts as no longer there,
    * `later…` is `{:later, "<id> is not ready."}` the first time it is asked
      and `:ok` from the second (its tries are counted per `{context["list"], id}`
      in `:persistent_term`, so give each test its own `"list"`),
    * `never…` is always `{:later, "<id> is not ready."}`,
    * any other id is left out.

  Key `"fake.touch"`; its subject is `"fake:" <> context["list"]`; `matching/4`
  takes the ids from `filter["ids"]`; `url/1` is `context["url"]`.
  """

  use Drayages.Operation

  @impl true
  def key, do: "fake.touch"

  @impl true
  def words(_params),
    do: %{doing: "Touching", done: "touched", noun: "row", plural: "rows", tail: ""}

  @impl true
  def subject(context), do: "fake:" <> context["list"]

  @impl true
  def limits, do: %{inline: 5, batch: 2, stagger_s: 1, later_s: 1}

  @impl true
  def matching(_context, filter, _actor, limit), do: Enum.take(filter["ids"] || [], limit)

  @impl true
  def url(context), do: context["url"]

  @impl true
  def perform(ids, _params, context, _actor) do
    Enum.reduce(ids, %{}, fn id, answers ->
      case answer(id, context["list"]) do
        :gone -> answers
        answer -> Map.put(answers, id, answer)
      end
    end)
  end

  defp answer("ok" <> _, _list), do: :ok
  defp answer("no" <> _ = id, _list), do: {:error, "#{id} was refused."}
  defp answer("never" <> _ = id, _list), do: {:later, "#{id} is not ready."}

  defp answer("later" <> _ = id, list) do
    key = {__MODULE__, list, id}
    tries = :persistent_term.get(key, 0)
    :persistent_term.put(key, tries + 1)
    if tries == 0, do: {:later, "#{id} is not ready."}, else: :ok
  end

  defp answer(_id, _list), do: :gone
end
