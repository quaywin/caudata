defmodule Caudata.UI.RowLayout do
  @moduledoc """
  Compact prefix-sum row layout for `LogsPane`.
  Maps log indices <-> wrapped screen rows in O(1) / O(log n) using a tuple of
  cumulative wrapped row offsets, with bounded per-line wrap-count memoization
  so filtering and scrolling stay fast even on 10,000-line buffers.
  """

  alias Caudata.UI.Cache

  defstruct starts: nil, total_rows: 0, count: 0, width: 1, wrap: true

  @type t :: %__MODULE__{
          starts: tuple() | nil,
          total_rows: non_neg_integer(),
          count: non_neg_integer(),
          width: pos_integer(),
          wrap: boolean()
        }

  @doc """
  Builds or fetches a cached `%RowLayout{}` for `lines` at `width`.
  When `wrap: false`, layout is O(1) with no prefix-sum tuple allocation.
  """
  def build(lines, width, opts \\ [])

  def build([], width, opts) do
    %__MODULE__{
      starts: nil,
      total_rows: 0,
      count: 0,
      width: max(1, width),
      wrap: Keyword.get(opts, :wrap, true)
    }
  end

  def build(lines, width, opts) when is_list(lines) do
    w = max(1, width)
    wrap? = Keyword.get(opts, :wrap, true)
    count = Keyword.get(opts, :count)

    if not wrap? do
      resolved_count = count || length(lines)

      %__MODULE__{
        starts: nil,
        total_rows: resolved_count,
        count: resolved_count,
        width: w,
        wrap: false
      }
    else
      cache_key =
        Keyword.get(opts, :cache_key) || default_cache_key(lines, count || length(lines), w)

      seq_range = Keyword.get(opts, :seq_range)

      Cache.fetch_latest(:row_layout_cache, {:layout, cache_key, w, true}, fn ->
        build_or_extend_wrapped(lines, count, w, seq_range)
      end)
    end
  end

  @doc """
  Total visual screen rows represented by this layout.
  """
  def total_rows(%__MODULE__{total_rows: total}), do: total

  @doc """
  Finds `{raw_idx, line_offset}` for `target_row` in O(log n) for wrapped
  layouts and O(1) for unwrapped layouts.
  """
  def row_to_log_offset(%__MODULE__{count: 0}, _target_row), do: {0, 0}
  def row_to_log_offset(%__MODULE__{}, target_row) when target_row <= 0, do: {0, 0}

  def row_to_log_offset(%__MODULE__{wrap: false, count: count}, target_row) do
    {min(target_row, count - 1), 0}
  end

  def row_to_log_offset(%__MODULE__{starts: starts, total_rows: total, count: count}, target_row) do
    if target_row >= total do
      {max(0, count - 1), 0}
    else
      idx = bsearch_row(starts, 0, count - 1, target_row)
      {idx, target_row - elem(starts, idx)}
    end
  end

  @doc """
  Returns `{start_row, end_row}` (inclusive) for log entry `raw_idx` in O(1).
  """
  def log_to_row_range(%__MODULE__{count: 0}, _raw_idx), do: {0, 0}

  def log_to_row_range(%__MODULE__{wrap: false, count: count}, raw_idx) do
    idx = raw_idx |> max(0) |> min(count - 1)
    {idx, idx}
  end

  def log_to_row_range(%__MODULE__{starts: starts, count: count}, raw_idx) do
    idx = raw_idx |> max(0) |> min(count - 1)
    {elem(starts, idx), elem(starts, idx + 1) - 1}
  end

  @doc """
  Returns the wrapped visual line count for a single line at `width`, sharing
  `ExLogFormatter`'s exact word-boundary + Unicode-width break engine so layout
  counts match rendered wrapped lines.
  """
  def line_row_count(%{message: msg}, width), do: line_row_count(msg, width)

  def line_row_count(line, width) when is_binary(line) do
    w = max(1, width)

    if byte_size(line) <= w and :binary.match(line, "\t") == :nomatch do
      1
    else
      Caudata.Native.wrap_line_count(line, w, true)
    end
  end

  def line_row_count(_other, _width), do: 1

  # ── Private Helpers ─────────────────────────────────────────────────

  defp build_or_extend_wrapped(lines, count_hint, w, {first_seq, last_seq, scope})
       when is_integer(first_seq) and is_integer(last_seq) and last_seq >= first_seq do
    expected_count = last_seq - first_seq + 1

    layout =
      case Process.get(:row_layout_seq_cache) do
        {{^scope, ^w}, prev_first, prev_last, %__MODULE__{starts: prev_starts} = prev}
        when is_tuple(prev_starts) and first_seq >= prev_first and first_seq <= prev_last + 1 and
               last_seq > prev_last and prev_last - prev_first + 1 == prev.count ->
          extend_wrapped(prev, first_seq - prev_first, last_seq - prev_last, lines, w)

        _ ->
          build_wrapped(lines, count_hint || expected_count, w)
      end

    if layout.count == expected_count do
      Process.put(:row_layout_seq_cache, {{scope, w}, first_seq, last_seq, layout})
    else
      Process.delete(:row_layout_seq_cache)
    end

    layout
  end

  defp build_or_extend_wrapped(lines, count_hint, w, _seq_range) do
    Process.delete(:row_layout_seq_cache)
    build_wrapped(lines, count_hint, w)
  end

  defp extend_wrapped(%__MODULE__{starts: prev_starts, count: prev_count}, drop, delta, lines, w) do
    keep_old = prev_count - drop
    base = elem(prev_starts, drop)

    {rev_starts, sum} =
      if keep_old > 0 do
        Enum.reduce((drop + 1)..prev_count, {[0], 0}, fn i, {acc, _sum} ->
          val = elem(prev_starts, i) - base
          {[val | acc], val}
        end)
      else
        {[0], 0}
      end

    tail_lines = Enum.take(lines, -delta)

    {final_rev_starts, total} =
      Enum.reduce(tail_lines, {rev_starts, sum}, fn line, {acc, cur_sum} ->
        next = cur_sum + line_row_count(line, w)
        {[next | acc], next}
      end)

    starts = final_rev_starts |> Enum.reverse() |> List.to_tuple()

    %__MODULE__{
      starts: starts,
      total_rows: total,
      count: tuple_size(starts) - 1,
      width: w,
      wrap: true
    }
  end

  defp build_wrapped(lines, count_hint, w) do
    {rev_starts, total} =
      Enum.reduce(lines, {[0], 0}, fn line, {acc, sum} ->
        next = sum + line_row_count(line, w)
        {[next | acc], next}
      end)

    starts = rev_starts |> Enum.reverse() |> List.to_tuple()
    max_count = tuple_size(starts) - 1
    actual_count = if is_integer(count_hint), do: min(count_hint, max_count), else: max_count

    %__MODULE__{
      starts: starts,
      total_rows: total,
      count: actual_count,
      width: w,
      wrap: true
    }
  end

  # Find greatest idx in [lo, hi] such that starts[idx] <= target < starts[idx + 1]
  defp bsearch_row(_starts, lo, hi, _target) when lo >= hi, do: lo

  defp bsearch_row(starts, lo, hi, target) do
    mid = div(lo + hi, 2)
    next_start = elem(starts, mid + 1)

    if next_start > target do
      if elem(starts, mid) <= target do
        mid
      else
        bsearch_row(starts, lo, mid - 1, target)
      end
    else
      bsearch_row(starts, mid + 1, hi, target)
    end
  end

  defp default_cache_key([first | _], count, w) when is_map(first) do
    {count, w, Map.get(first, :seq) || Map.get(first, :timestamp) || Map.get(first, :message)}
  end

  defp default_cache_key([first | _], count, w), do: {count, w, first}
  defp default_cache_key(_, count, w), do: {count, w, nil}
end
