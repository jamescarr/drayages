defmodule Drayages.SelectionTest do
  use ExUnit.Case, async: true

  alias Drayages.Selection

  @page ~w(a b c)

  defp ticked(ids),
    do: Enum.reduce(ids, Selection.new(), &Selection.update(&2, %{"id" => &1}, @page))

  test "a new selection ticks nothing" do
    selection = Selection.new()

    assert Selection.empty?(selection)
    assert Selection.count(selection, 40) == 0
    refute Selection.member?(selection, "a")
    assert Selection.page_state(selection, @page) == :none
  end

  test "clear unticks everything and is read before every other key" do
    all = Selection.update(Selection.new(), %{"all" => "true"}, @page)

    assert Selection.update(all, %{"clear" => "true", "all" => "true"}, @page) == Selection.new()
    assert Selection.update(ticked(~w(a)), %{"clear" => "true"}, @page) == Selection.new()
  end

  test "all ticks every row of the page and selects the list's total" do
    selection = Selection.update(ticked(~w(a)), %{"all" => "true"}, @page)

    assert selection.all?
    assert Selection.page_state(selection, @page) == :all
    assert Selection.count(selection, 40) == 40
    refute Selection.empty?(selection)
  end

  test "the page's box ticks the whole page, from none or from some, and only the page" do
    for from <- [Selection.new(), ticked(~w(b))] do
      selection = Selection.update(from, %{"page" => "true"}, @page)

      assert selection == %Selection{ids: MapSet.new(@page), all?: false}
      assert Selection.count(selection, 40) == 3
    end
  end

  test "the page's box unticks a fully ticked page, with every row that matches too" do
    assert Selection.update(ticked(@page), %{"page" => "true"}, @page) == Selection.new()

    all = Selection.update(Selection.new(), %{"all" => "true"}, @page)
    assert Selection.update(all, %{"page" => "true"}, @page) == Selection.new()
  end

  test "a row of the page flips both ways; an id not on the page changes nothing" do
    selection = Selection.update(Selection.new(), %{"id" => "b"}, @page)
    assert Selection.member?(selection, "b")

    assert Selection.update(selection, %{"id" => "b"}, @page) == Selection.new()
    assert Selection.update(selection, %{"id" => "z"}, @page) == selection
  end

  test "flipping one row after all leaves the rest of the page ticked and all off" do
    all = Selection.update(Selection.new(), %{"all" => "true"}, @page)
    selection = Selection.update(all, %{"id" => "b"}, @page)

    refute selection.all?
    assert selection.ids == MapSet.new(~w(a c))
    assert Selection.count(selection, 40) == 2
    refute Selection.offer_all?(selection, @page, 40)
  end

  test "params with none of the keys change nothing; a value the browser sent is not read" do
    selection = ticked(~w(a))

    assert Selection.update(selection, %{"value" => "on"}, @page) == selection

    assert Selection.update(selection, %{"id" => "b", "value" => "false"}, @page).ids ==
             MapSet.new(~w(a b))

    assert Selection.update(selection, %{}, @page) == selection
  end

  describe "a range, from the box used before" do
    @long ~w(a b c d e)

    defp ticked_on_long(ids),
      do: Enum.reduce(ids, Selection.new(), &Selection.update(&2, %{"id" => &1}, @long))

    test "with from, every row between the two takes what the row becomes" do
      assert Selection.update(ticked_on_long(~w(b)), %{"id" => "d", "from" => "b"}, @long).ids ==
               MapSet.new(~w(b c d))

      # Backwards: the page's order decides, not which box came first.
      assert Selection.update(ticked_on_long(~w(d)), %{"id" => "a", "from" => "d"}, @long).ids ==
               MapSet.new(~w(a b c d))

      # The row ticked becomes unticked, and so does everything to the box before it.
      page = Selection.update(Selection.new(), %{"page" => "true"}, @long)

      assert Selection.update(page, %{"id" => "c", "from" => "a"}, @long).ids ==
               MapSet.new(~w(d e))

      all = Selection.update(Selection.new(), %{"all" => "true"}, @long)
      selection = Selection.update(all, %{"id" => "b", "from" => "a"}, @long)

      assert selection.ids == MapSet.new(~w(c d e))
      refute selection.all?
    end

    test "a from that is not on the page, is the row itself or is no id flips the one row" do
      selection = ticked_on_long(~w(a))
      flipped = Selection.update(selection, %{"id" => "b"}, @long)

      for from <- ["z", "b", %{}] do
        assert Selection.update(selection, %{"id" => "b", "from" => from}, @long) == flipped
      end
    end

    test "range and set" do
      assert Selection.range(@long, "d", "b") == ~w(b c d)
      assert Selection.range(@long, nil, "b") == ["b"]
      assert Selection.range(@long, "a", "z") == ["z"]

      all = Selection.update(Selection.new(), %{"all" => "true"}, @long)
      assert Selection.set(all, ~w(x y), true, @long) == all
      assert Selection.set(Selection.new(), ~w(a x), true, @long).ids == MapSet.new(~w(a))
    end
  end

  test "keep holds the ticked ids still on the page read again" do
    assert Selection.keep(ticked(~w(a b)), ~w(b c d)) == %Selection{
             ids: MapSet.new(~w(b)),
             all?: false
           }
  end

  test "keep with all holds every id of the new page" do
    all = Selection.update(Selection.new(), %{"all" => "true"}, @page)

    assert Selection.keep(all, ~w(d e)) == %Selection{ids: MapSet.new(~w(d e)), all?: true}
  end

  test "count is the ticked ids, or the list's total with all" do
    assert Selection.count(ticked(~w(a c)), 40) == 2

    assert Selection.count(Selection.update(Selection.new(), %{"all" => "true"}, @page), 312) ==
             312
  end

  test "page_state says how much of the page is ticked; an empty page is none" do
    assert Selection.page_state(ticked(~w(a)), []) == :none
    assert Selection.page_state(ticked(~w(a)), ~w(d e)) == :none
    assert Selection.page_state(ticked(~w(a)), @page) == :some
    assert Selection.page_state(ticked(@page), @page) == :all
  end

  test "every row is offered only on a ticked page of a longer list, until it is taken" do
    page = Selection.update(Selection.new(), %{"page" => "true"}, @page)

    assert Selection.offer_all?(page, @page, 40)
    refute Selection.offer_all?(page, @page, 3)
    refute Selection.offer_all?(ticked(~w(a b)), @page, 40)
    refute Selection.offer_all?(Selection.update(page, %{"all" => "true"}, @page), @page, 40)
  end

  test "scope names the sorted ids, or the list's filter with all" do
    assert Selection.scope(ticked(~w(c a b)), %{"kind" => "pdf"}) == {:ids, ~w(a b c)}

    all = Selection.update(Selection.new(), %{"all" => "true"}, @page)
    assert Selection.scope(all, %{"kind" => "pdf"}) == {:matching, %{"kind" => "pdf"}}
  end

  test "the page ticked, the offer taken, then one row unticked" do
    s = Selection.update(Selection.new(), %{"page" => "true"}, @page)
    t = Selection.update(s, %{"all" => "true"}, @page)
    v = Selection.update(t, %{"id" => "b"}, @page)

    assert {Selection.offer_all?(s, @page, 40), Selection.count(t, 40),
            Selection.scope(t, %{"kind" => "pdf"}), Selection.count(v, 40),
            Selection.page_state(v, @page), Selection.scope(v, %{})} ==
             {true, 40, {:matching, %{"kind" => "pdf"}}, 2, :some, {:ids, ["a", "c"]}}
  end
end
