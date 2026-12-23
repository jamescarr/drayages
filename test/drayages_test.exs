defmodule DrayagesTest do
  # async: false: tests set `config :drayages`.
  use ExUnit.Case, async: false

  defmodule Watched do
    @moduledoc """
    An operation that tells the test which batches it was asked, refuses every
    row with params `"refuse"`, and answers an id starting with `x` with one
    shared sentence.
    """
    use Drayages.Operation

    @impl true
    def key, do: "test.watched"

    @impl true
    def words(_params),
      do: %{doing: "Watching", done: "watched", noun: "row", plural: "rows", tail: ""}

    @impl true
    def subject(context), do: "watched:" <> context["list"]

    @impl true
    def check(%{"refuse" => true}, _context, _actor), do: {:error, "Those rows are locked."}
    def check(_params, _context, _actor), do: :ok

    @impl true
    def matching(_context, filter, _actor, limit), do: Enum.take(filter["ids"] || [], limit)

    @impl true
    def perform(ids, _params, context, _actor) do
      send(context["test"], {:batch, ids})
      Map.new(ids, &{&1, answer(&1)})
    end

    defp answer("x" <> _), do: {:error, "That row is locked."}
    defp answer(_id), do: :ok
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:drayages, :operations)
      Application.delete_env(:drayages, :limits)
    end)
  end

  defp list, do: %{"list" => "t#{System.unique_integer([:positive])}"}

  defp watched(params \\ %{}, scope) do
    Drayages.start(Watched, scope, params, Map.put(list(), "test", self()), nil)
  end

  defp tally(scope), do: Drayages.start(Drayages.Fake, scope, %{}, list(), nil)

  defp sentence(tally), do: Drayages.sentence(Drayages.Fake, %{}, tally)

  defp words, do: Drayages.Fake.words(%{})

  # Changes more rows in the request than `Drayages.Fake`'s inline limit of five.
  defp inline_up_to(n), do: Application.put_env(:drayages, :limits, %{inline: n})

  test "counts what was changed, what was not and why, and what was no longer there" do
    assert {:done, t} = tally({:ids, ~w(ok1 ok2 no1 gone1 later1)})

    assert t == %{
             total: 5,
             done: 2,
             failed: 2,
             gone: 1,
             errors: ["no1 was refused.", "later1 is not ready."]
           }

    assert sentence(t) ==
             "2 of 5 rows touched. 2 were not: no1 was refused. later1 is not ready. " <>
               "1 was no longer there."
  end

  test "every row changed is said with its count" do
    assert {:done, t} = tally({:ids, ~w(ok1 ok2 ok3)})
    assert sentence(t) == "3 rows touched."

    assert {:done, t} = tally({:ids, ~w(ok1)})
    assert sentence(t) == "1 row touched."
  end

  test "one row not changed and one gone are each said in the singular" do
    assert {:done, t} = tally({:ids, ~w(ok1 no1 gone1)})

    assert sentence(t) ==
             "1 of 3 rows touched. 1 was not: no1 was refused. 1 was no longer there."
  end

  test "counts in the sentence have their thousands separated" do
    t = %{total: 1240, done: 1236, failed: 3, gone: 1, errors: ["no1 was refused."]}

    assert sentence(t) ==
             "1,236 of 1,240 rows touched. 3 were not: no1 was refused. 1 was no longer there."
  end

  test "a filter changes the rows it names, as the same ids would" do
    ids = ~w(ok1 no1 gone1 ok2)
    assert tally({:matching, %{"ids" => ids}}) == tally({:ids, ids})
  end

  test "nothing selected changes nothing" do
    assert tally({:ids, []}) == {:error, "Nothing is selected."}
    assert tally({:matching, %{}}) == {:error, "Nothing is selected."}
  end

  test "more than 10,000 rows are refused with a sentence, by ids and by a filter" do
    too_many = Enum.map(1..10_001, &"ok#{&1}")

    refusal =
      {:error,
       "That is more than 10,000 rows. At most 10,000 are changed at a time: " <>
         "narrow the list with a search or a filter."}

    assert watched({:ids, too_many}) == refusal
    assert watched({:matching, %{"ids" => too_many}}) == refusal
    refute_received {:batch, _}

    inline_up_to(10_000)
    assert {:done, %{total: 10_000, done: 10_000}} = tally({:ids, Enum.take(too_many, 10_000)})
  end

  test "an operation's check that refuses changes nothing" do
    assert watched(%{"refuse" => true}, {:ids, ~w(a b)}) == {:error, "Those rows are locked."}
    refute_received {:batch, _}
  end

  test "repeated ids are changed once, and every id is a string" do
    assert {:done, %{total: 2, done: 2}} = watched({:ids, ["a", :a, "b", "a"]})
    assert_received {:batch, ["a", "b"]}

    assert {:done, %{total: 2}} = watched({:ids, [1, "1", 2]})
    assert_received {:batch, ["1", "2"]}
  end

  test "rows go to the operation a batch at a time, in order" do
    assert {:done, %{done: 25}} = watched({:ids, Enum.map(1..25, &"r#{&1}")})

    assert_received {:batch, first}
    assert first == Enum.map(1..10, &"r#{&1}")
    assert_received {:batch, second}
    assert second == Enum.map(11..20, &"r#{&1}")
    assert_received {:batch, last}
    assert last == Enum.map(21..25, &"r#{&1}")
  end

  test "a row not ready counts as not changed, with its sentence" do
    assert {:done, %{done: 0, failed: 1, errors: ["never1 is not ready."]}} =
             tally({:ids, ~w(never1)})
  end

  test "the first five distinct sentences are kept, in order" do
    inline_up_to(10)
    ids = Enum.map(1..7, &"no#{&1}")
    assert {:done, %{failed: 7, errors: errors}} = tally({:ids, ids})
    assert errors == Enum.map(1..5, &"no#{&1} was refused.")

    assert {:done, %{done: 1, failed: 2, errors: ["That row is locked."]}} =
             watched({:ids, ~w(x1 a x2)})
  end

  test "counted writes one row and thousands of rows" do
    assert Drayages.counted(1, words()) == "1 row"
    assert Drayages.counted(0, words()) == "0 rows"
    assert Drayages.counted(1240, words()) == "1,240 rows"
    assert Drayages.counted(1_000_000, words()) == "1,000,000 rows"
  end

  test "up to the operation's inline limit the change is made in the request" do
    assert {:done, %{total: 5, done: 5}} = tally({:ids, ~w(ok1 ok2 ok3 ok4 ok5)})
  end

  test "above the inline limit only a person may start a change" do
    assert tally({:ids, ~w(ok1 ok2 ok3 ok4 ok5 ok6)}) ==
             {:error, "You are not allowed to do that"}
  end

  describe "configuration" do
    test "operations/0 holds the configured operations" do
      Application.put_env(:drayages, :operations, %{"fake.touch" => Drayages.Fake})
      assert Drayages.operations()["fake.touch"] == Drayages.Fake
    end

    test "configured limits are merged over an operation's own and size its batches" do
      Application.put_env(:drayages, :limits, %{batch: 3})
      assert Drayages.limits(Drayages.Fake) == %{inline: 5, batch: 3, stagger_s: 1, later_s: 1}

      assert {:done, %{done: 4}} = watched({:ids, ~w(a b c d)})
      assert_received {:batch, ["a", "b", "c"]}
      assert_received {:batch, ["d"]}
    end
  end
end
