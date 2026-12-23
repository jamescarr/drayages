defmodule Drayages.Selection do
  @moduledoc """
  The rows of a list that are ticked: some rows of the page shown, or every row
  that matches the list.

  Pure data, no Phoenix. A selection is of the page shown: a LiveView makes a
  new one whenever its list's page, sort, search or filter changes. Ids are
  strings. What a tick does is decided here, from the selection the server
  holds and the ids of the page; a `"value"` the browser sends is never read,
  and a `"from"` only as an id of the page.

      socket = assign(socket, :selected, Selection.new())

      def handle_event("select", params, socket),
        do: {:noreply, update(socket, :selected, &Selection.update(&1, params, page_ids(socket)))}

      Drayages.start(operation, Selection.scope(socket.assigns.selected, filter), params, context, user)

  Once the whole page is ticked on a longer list, `offer_all?/3` says to offer
  every row that matches; taking the offer sets `all?`, and `scope/2` then
  names the list's filter instead of ids.
  """

  defstruct ids: MapSet.new(), all?: false

  @type t :: %__MODULE__{ids: MapSet.t(String.t()), all?: boolean()}

  @doc "A selection with nothing ticked."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Applies the params of a `"select"` event, tried in this order:

    * `"clear"` - nothing ticked,
    * `"all"` - every id of the page, and every row that matches the list,
    * `"page"` - unticks everything when the whole page is ticked, else ticks
      the whole page (and only the page),
    * `"id"` - an id of the page flips that row, and the selection is of the
      page only. With `"from"`, another id of the page (the box used before this
      one, sent while Shift is held), every row from that one to this one takes
      what the row becomes: ticked when it was not ticked, unticked when it was.

  Anything else, an id that is not on the page included, changes nothing.
  """
  @spec update(t(), map(), [String.t()]) :: t()
  def update(%__MODULE__{} = selection, params, page_ids)
      when is_map(params) and is_list(page_ids) do
    cond do
      Map.has_key?(params, "clear") ->
        new()

      Map.has_key?(params, "all") ->
        %__MODULE__{ids: MapSet.new(page_ids), all?: true}

      Map.has_key?(params, "page") ->
        if page_state(selection, page_ids) == :all,
          do: new(),
          else: %__MODULE__{ids: MapSet.new(page_ids), all?: false}

      is_binary(params["id"]) and params["id"] in page_ids ->
        id = params["id"]
        set(selection, range(page_ids, params["from"], id), not member?(selection, id), page_ids)

      true ->
        selection
    end
  end

  @doc """
  The ids of the page from `from` to `to`, both included and in the page's order,
  whichever of the two comes first. Only `to` when `from` is not an id of the
  page (nil, a row since gone) or `to` is not.
  """
  @spec range([String.t()], term(), String.t()) :: [String.t()]
  def range(page_ids, from, to) when is_list(page_ids) do
    with a when is_integer(a) <- Enum.find_index(page_ids, &(&1 == from)),
         b when is_integer(b) <- Enum.find_index(page_ids, &(&1 == to)) do
      Enum.slice(page_ids, min(a, b)..max(a, b))
    else
      nil -> [to]
    end
  end

  @doc """
  Ticks (`tick?` true) or unticks those of `ids` that are on the page; the
  selection is then of the page only. None of them on the page changes nothing.
  """
  @spec set(t(), [String.t()], boolean(), [String.t()]) :: t()
  def set(%__MODULE__{} = selection, ids, tick?, page_ids)
      when is_list(ids) and is_boolean(tick?) and is_list(page_ids) do
    case Enum.filter(ids, &(&1 in page_ids)) do
      [] ->
        selection

      rows when tick? ->
        %__MODULE__{ids: MapSet.union(selection.ids, MapSet.new(rows)), all?: false}

      rows ->
        %__MODULE__{ids: MapSet.difference(selection.ids, MapSet.new(rows)), all?: false}
    end
  end

  @doc """
  The selection after the page is read again: the ticked ids still on it, or,
  with `all?`, every id of the new page.
  """
  @spec keep(t(), [String.t()]) :: t()
  def keep(%__MODULE__{all?: true} = selection, page_ids),
    do: %{selection | ids: MapSet.new(page_ids)}

  def keep(%__MODULE__{ids: ids} = selection, page_ids),
    do: %{selection | ids: MapSet.intersection(ids, MapSet.new(page_ids))}

  @doc "Whether the row of `id` is ticked."
  @spec member?(t(), String.t()) :: boolean()
  def member?(%__MODULE__{ids: ids}, id), do: MapSet.member?(ids, id)

  @doc "Whether nothing is ticked."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{ids: ids, all?: all?}), do: not all? and MapSet.size(ids) == 0

  @doc "How many rows are selected: the list's `total` with `all?`, else the ticked ids."
  @spec count(t(), non_neg_integer()) :: non_neg_integer()
  def count(%__MODULE__{all?: true}, total), do: total
  def count(%__MODULE__{ids: ids}, _total), do: MapSet.size(ids)

  @doc "How much of the page is ticked: `:none`, `:some` or `:all`. An empty page is `:none`."
  @spec page_state(t(), [String.t()]) :: :none | :some | :all
  def page_state(%__MODULE__{}, []), do: :none

  def page_state(%__MODULE__{ids: ids}, page_ids) do
    case Enum.count(page_ids, &MapSet.member?(ids, &1)) do
      0 -> :none
      n when n == length(page_ids) -> :all
      _some -> :some
    end
  end

  @doc """
  Whether to offer every row that matches: the whole page is ticked, the
  offer is not taken yet, and the list holds more rows than the page.
  """
  @spec offer_all?(t(), [String.t()], non_neg_integer()) :: boolean()
  def offer_all?(%__MODULE__{all?: all?} = selection, page_ids, total) do
    not all? and total > length(page_ids) and page_state(selection, page_ids) == :all
  end

  @doc """
  What the selection names, as the second argument of `Drayages.start/5`:
  `{:matching, filter}` with `all?`, else `{:ids, ids}` sorted.
  """
  @spec scope(t(), map()) :: {:matching, map()} | {:ids, [String.t()]}
  def scope(%__MODULE__{all?: true}, filter), do: {:matching, filter}
  def scope(%__MODULE__{ids: ids}, _filter), do: {:ids, Enum.sort(ids)}
end
