defmodule Caudata.UI.LogsSelection do
  @moduledoc """
  Pure helpers for character-level (`:char`) and line-level (`:line`) selection,
  horizontal span slicing (for No-Wrap mode), span highlight splitting, smart
  log-token detection (double-click), and scrollbar mark bucketing.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.Span

  @token_patterns [
    # UUID
    ~r/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/,
    # URL
    ~r|https?://[^\s"'<>)\]]+|,
    # Bracketed IPv6 with optional port
    ~r/\[[0-9a-fA-F:]+\](?::\d{1,5})?/,
    # IPv4 with optional port or CIDR
    ~r/\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5}|\/\d{1,2})?\b/,
    # Path
    ~r|/(?:[^\s"'<>:,;)\]]+)|
  ]

  @doc """
  Normalizes two `{raw_idx, col}` positions into `{start_pos, end_pos_exclusive}`.
  Returns `nil` when anchor == cursor (no dragged span).
  If `inclusive?: true` (drag / double-click), the end cell is included.
  """
  def char_range_bounds(anchor, cursor, inclusive? \\ true)

  def char_range_bounds({a_idx, a_col}, {c_idx, c_col}, inclusive?)
      when is_integer(a_idx) and is_integer(a_col) and is_integer(c_idx) and is_integer(c_col) do
    cond do
      not inclusive? and a_idx == c_idx and a_col == c_col ->
        nil

      {a_idx, a_col} <= {c_idx, c_col} ->
        if inclusive? do
          {{a_idx, max(0, a_col)}, {c_idx, max(0, c_col) + 1}}
        else
          {{a_idx, max(0, a_col)}, {c_idx, max(0, c_col)}}
        end

      true ->
        if inclusive? do
          {{c_idx, max(0, c_col)}, {a_idx, max(0, a_col) + 1}}
        else
          {{c_idx, max(0, c_col)}, {a_idx, max(0, a_col)}}
        end
    end
  end

  def char_range_bounds(_, _, _), do: nil

  @doc """
  Returns the plain text length and concatenated string for a list of `%Span{}`.
  """
  def spans_text(spans) do
    Enum.map_join(spans, & &1.content)
  end

  @doc """
  Splits spans so characters inside `[sel_lo, sel_hi)` receive `bg` (preserving
  each span's foreground and modifiers). Fast-paths when range does not intersect.
  """
  def highlight_span_range(spans, seg_start_col, sel_lo, sel_hi, bg, fg \\ nil, skip_bg \\ nil) do
    {result_rev, _pos} =
      Enum.reduce(spans, {[], seg_start_col}, fn %Span{content: content, style: style} = span,
                                                 {acc, pos} ->
        len = String.length(content)
        span_end = pos + len
        hl_style = if fg != nil, do: %{style | bg: bg, fg: fg}, else: %{style | bg: bg}

        cond do
          len == 0 ->
            {[span | acc], pos}

          skip_bg != nil and style.bg == skip_bg ->
            {[span | acc], span_end}

          span_end <= sel_lo or pos >= sel_hi ->
            {[span | acc], span_end}

          pos >= sel_lo and span_end <= sel_hi ->
            {[%{span | style: hl_style} | acc], span_end}

          true ->
            left_len = max(0, sel_lo - pos)
            mid_end = min(len, sel_hi - pos)
            mid_len = max(0, mid_end - left_len)

            acc =
              if left_len > 0 do
                left = String.slice(content, 0, left_len)
                [Span.new(left, style: style) | acc]
              else
                acc
              end

            acc =
              if mid_len > 0 do
                mid = String.slice(content, left_len, mid_len)
                [Span.new(mid, style: hl_style) | acc]
              else
                acc
              end

            acc =
              if mid_end < len do
                right = String.slice(content, mid_end, len - mid_end)
                [Span.new(right, style: style) | acc]
              else
                acc
              end

            {acc, span_end}
        end
      end)

    Enum.reverse(result_rev)
  end

  @doc """
  Applies active `:char` selection highlighting to a single visible row's chunk spans.
  Returns `spans` unchanged when the row is outside the selection range.
  """
  def apply_char_selection(spans, _raw_idx, _seg_start_col, nil, _bg), do: spans

  def apply_char_selection(
        spans,
        raw_idx,
        seg_start_col,
        {{lo_idx, lo_col}, {hi_idx, hi_col}},
        bg
      ) do
    cond do
      raw_idx < lo_idx or raw_idx > hi_idx ->
        spans

      true ->
        sel_lo = if raw_idx == lo_idx, do: lo_col, else: 0
        sel_hi = if raw_idx == hi_idx, do: hi_col, else: 1_000_000_000
        highlight_span_range(spans, seg_start_col, sel_lo, sel_hi, bg)
    end
  end

  @doc """
  Horizontally slices spans starting at character offset `scroll_x` up to `max_width`
  characters (used in No-Wrap mode so prefix/timestamp gutters stay pinned).
  """
  def slice_spans_horizontal(spans, scroll_x, max_width) do
    offset = max(0, scroll_x)
    limit = max(1, max_width)

    if offset == 0 do
      take_spans(spans, limit, [])
    else
      spans
      |> drop_spans(offset)
      |> take_spans(limit, [])
    end
  end

  defp drop_spans([], _rem), do: []
  defp drop_spans(spans, rem) when rem <= 0, do: spans

  defp drop_spans([%Span{content: content, style: style} | rest], rem) do
    len = String.length(content)

    cond do
      len <= rem ->
        drop_spans(rest, rem - len)

      true ->
        [Span.new(String.slice(content, rem, len - rem), style: style) | rest]
    end
  end

  defp take_spans([], _rem, acc), do: Enum.reverse(acc)
  defp take_spans(_spans, rem, acc) when rem <= 0, do: Enum.reverse(acc)

  defp take_spans([%Span{content: content, style: style} = span | rest], rem, acc) do
    len = String.length(content)

    cond do
      len == 0 ->
        take_spans(rest, rem, acc)

      len <= rem ->
        take_spans(rest, rem - len, [span | acc])

      true ->
        clipped = Span.new(String.slice(content, 0, rem), style: style)
        Enum.reverse([clipped | acc])
    end
  end

  @doc """
  Finds `{start_col, end_col_inclusive}` for the smart log token under `col`
  (UUID -> URL -> IP -> Path -> `key=value` value -> word).
  """
  def smart_token_bounds("", _col), do: nil

  def smart_token_bounds(text, col) when is_binary(text) and is_integer(col) do
    len = String.length(text)

    if len == 0 do
      nil
    else
      target = col |> max(0) |> min(len - 1)

      match_from_patterns(text, target) ||
        match_kv_value(text, target) ||
        match_word(text, target)
    end
  end

  defp match_from_patterns(text, target) do
    Enum.find_value(@token_patterns, fn regex ->
      find_spanning_match(regex, text, target)
    end)
  end

  defp find_spanning_match(regex, text, target) do
    # Compute target byte position from grapheme index
    case Regex.scan(regex, text, return: :index) do
      [] ->
        nil

      matches ->
        Enum.find_value(matches, fn [{byte_start, byte_len} | _] ->
          start_col = byte_offset_to_col(text, byte_start)
          match_len = text |> binary_part(byte_start, byte_len) |> String.length()
          end_col = start_col + match_len - 1

          if target >= start_col and target <= end_col do
            {start_col, end_col}
          else
            nil
          end
        end)
    end
  end

  defp match_kv_value(text, target) do
    case Regex.scan(~r/[a-zA-Z0-9_.-]+=(?:"([^"]*)"|([^\s,;)\]]+))/, text, return: :index) do
      [] ->
        nil

      matches ->
        Enum.find_value(matches, fn captures ->
          # Pick the non-negative capture group (quoted or unquoted value)
          val_cap =
            captures
            |> Enum.drop(1)
            |> Enum.find(fn {pos, len} -> pos >= 0 and len > 0 end)

          case val_cap do
            {byte_start, byte_len} ->
              start_col = byte_offset_to_col(text, byte_start)
              val_len = text |> binary_part(byte_start, byte_len) |> String.length()
              end_col = start_col + val_len - 1

              if target >= start_col and target <= end_col do
                {start_col, end_col}
              else
                nil
              end

            _ ->
              nil
          end
        end)
    end
  end

  defp match_word(text, target) do
    graphemes = text |> String.graphemes() |> List.to_tuple()
    len = tuple_size(graphemes)
    ch = if target < len, do: elem(graphemes, target), else: " "

    pred =
      cond do
        word_char?(ch) -> &word_char?/1
        String.trim(ch) == "" -> fn c -> String.trim(c) == "" end
        true -> fn c -> String.trim(c) != "" and not word_char?(c) end
      end

    start_col = expand_left(graphemes, target, pred)
    end_col = expand_right(graphemes, target, len - 1, pred)
    {start_col, end_col}
  end

  defp word_char?(ch), do: Regex.match?(~r/^[a-zA-Z0-9_.-]$/, ch)

  defp expand_left(graphemes, idx, pred) do
    if idx > 0 and pred.(elem(graphemes, idx - 1)) do
      expand_left(graphemes, idx - 1, pred)
    else
      idx
    end
  end

  defp expand_right(graphemes, idx, max_idx, pred) do
    if idx < max_idx and pred.(elem(graphemes, idx + 1)) do
      expand_right(graphemes, idx + 1, max_idx, pred)
    else
      idx
    end
  end

  @doc """
  Highlights every match of `matcher` (`%Regex{}` or literal non-empty string)
  within `chunk_spans` (zero allocations when there are no matches).
  """
  def apply_search_highlight(chunk_spans, matcher, skip_bg \\ nil)
  def apply_search_highlight(chunk_spans, nil, _skip_bg), do: chunk_spans
  def apply_search_highlight(chunk_spans, "", _skip_bg), do: chunk_spans

  def apply_search_highlight(chunk_spans, matcher, skip_bg) do
    text = spans_text(chunk_spans)
    ranges = find_match_col_ranges(text, matcher)

    Enum.reduce(ranges, chunk_spans, fn {lo, hi}, acc ->
      highlight_span_range(acc, 0, lo, hi, :yellow, :black, skip_bg)
    end)
  end

  defp find_match_col_ranges("", _matcher), do: []

  defp find_match_col_ranges(text, %Regex{} = re) do
    case Regex.scan(re, text, return: :index) do
      [] ->
        []

      matches ->
        Enum.flat_map(matches, fn
          [{byte_start, byte_len} | _] when byte_len > 0 ->
            start_col = byte_offset_to_col(text, byte_start)
            len = text |> binary_part(byte_start, byte_len) |> String.length()
            [{start_col, start_col + len}]

          _ ->
            []
        end)
    end
  end

  defp find_match_col_ranges(text, literal) when is_binary(literal) do
    case :binary.matches(text, literal) do
      [] ->
        []

      matches ->
        lit_len = String.length(literal)

        Enum.map(matches, fn {byte_start, _byte_len} ->
          start_col = byte_offset_to_col(text, byte_start)
          {start_col, start_col + lit_len}
        end)
    end
  end

  defp byte_offset_to_col(_text, 0), do: 0

  defp byte_offset_to_col(text, byte_offset) do
    text |> binary_part(0, byte_offset) |> String.length()
  end

  @doc """
  Extracts text for a `:char` selection range using formatted line text so the
  copied output matches what the user swept over on screen.
  """
  def extract_char_text(displayed_logs, {lo_idx, lo_col}, {hi_idx, hi_col}, format_text_fn)
      when is_function(format_text_fn, 1) do
    total = length(displayed_logs)

    if total == 0 or lo_idx >= total do
      ""
    else
      clamped_hi = min(hi_idx, total - 1)

      displayed_logs
      |> Enum.slice(lo_idx..clamped_hi)
      |> Enum.with_index(lo_idx)
      |> Enum.map(fn {entry, idx} ->
        text = format_text_fn.(entry)
        len = String.length(text)
        start_c = if idx == lo_idx, do: min(max(0, lo_col), len), else: 0
        end_c = if idx == hi_idx, do: min(max(0, hi_col), len), else: len

        if end_c > start_c do
          String.slice(text, start_c, end_c - start_c)
        else
          ""
        end
      end)
      |> Enum.join("\n")
    end
  end

  @doc """
  Computes scrollbar thumb `{thumb_top, thumb_height}` for a given track height,
  total content length, and current scroll offset.
  """
  def scrollbar_thumb(track_h, total_rows, scroll_pos)
      when track_h > 0 and total_rows > track_h do
    thumb_h = max(1, div(track_h * track_h, total_rows))
    max_scroll = max(1, total_rows - track_h)
    max_top = max(0, track_h - thumb_h)
    clamped_pos = scroll_pos |> max(0) |> min(max_scroll)
    thumb_top = div(clamped_pos * max_top, max_scroll)
    {thumb_top, thumb_h}
  end

  def scrollbar_thumb(track_h, _total_rows, _scroll_pos), do: {0, max(1, track_h)}

  @doc """
  Converts a thumb top row `thumb_top` inside `track_h` back to a scroll offset.
  """
  def scrollbar_pos_for_thumb(track_h, total_rows, thumb_top)
      when track_h > 0 and total_rows > track_h do
    {_t, thumb_h} = scrollbar_thumb(track_h, total_rows, 0)
    max_top = track_h - thumb_h
    max_scroll = total_rows - track_h

    cond do
      max_top <= 0 -> 0
      thumb_top <= 0 -> 0
      thumb_top >= max_top -> max_scroll
      true -> div(thumb_top * max_scroll, max_top)
    end
  end

  def scrollbar_pos_for_thumb(_track_h, _total_rows, _thumb_top), do: 0

  @doc """
  Buckets `displayed_logs` into `track_h` scrollbar rows, keeping the highest
  priority mark per row (`:error` > `:warn` > `:search`) and the first matching
  log index for jump-on-click. Uses 2 sub-slots per row (`▀`, `▄`, `█`).
  """
  def build_scroll_marks(displayed_logs, track_h, filter_active?, severity_fn)
      when track_h > 0 and is_function(severity_fn, 1) do
    total = length(displayed_logs)

    if total <= track_h or total == 0 do
      %{}
    else
      total_slots = track_h * 2

      {buckets, _idx} =
        Enum.reduce(displayed_logs, {%{}, 0}, fn entry, {acc, idx} ->
          kind = classify_mark(entry, filter_active?, severity_fn)

          if kind == nil do
            {acc, idx + 1}
          else
            slot = min(total_slots - 1, div(idx * total_slots, total))
            row = div(slot, 2)
            half = rem(slot, 2)
            {put_mark(acc, row, half, kind, idx), idx + 1}
          end
        end)

      buckets
    end
  end

  def build_scroll_marks(_logs, _track_h, _filter_active?, _severity_fn), do: %{}

  defp classify_mark(entry, filter_active?, severity_fn) do
    {is_err, sev} = severity_fn.(entry)

    cond do
      is_err or sev >= 4 -> :error
      sev == 3 -> :warn
      filter_active? -> :search
      true -> nil
    end
  end

  defp mark_rank(:error), do: 3
  defp mark_rank(:warn), do: 2
  defp mark_rank(:search), do: 1

  defp put_mark(acc, row, half, kind, idx) do
    existing = Map.get(acc, row, %{top: nil, bot: nil, first_idx: idx, kind: kind})
    key = if half == 0, do: :top, else: :bot
    curr_slot = Map.get(existing, key)

    updated =
      if curr_slot == nil or mark_rank(kind) > mark_rank(curr_slot) do
        Map.put(existing, key, kind)
      else
        existing
      end

    updated =
      if mark_rank(kind) > mark_rank(existing.kind) do
        %{updated | kind: kind, first_idx: idx}
      else
        updated
      end

    Map.put(acc, row, updated)
  end

  @doc """
  Renders a single scrollbar mark cell overlay glyph and style.
  """
  def mark_glyph_and_style(%{top: top, bot: bot, kind: kind}, on_thumb?) do
    fg = mark_color(kind)

    cond do
      on_thumb? ->
        {"▐", %Style{fg: fg, bg: :cyan}}

      top != nil and bot != nil and top == bot ->
        {"█", %Style{fg: fg}}

      top != nil and bot != nil ->
        {"▀", %Style{fg: mark_color(top), bg: mark_color(bot)}}

      top != nil ->
        {"▀", %Style{fg: mark_color(top)}}

      bot != nil ->
        {"▄", %Style{fg: mark_color(bot)}}

      true ->
        {" ", %Style{}}
    end
  end

  defp mark_color(:error), do: :red
  defp mark_color(:warn), do: :yellow
  defp mark_color(:search), do: :cyan
end
