defmodule Caudata.UI.RowLayoutAndSelectionTest do
  use ExUnit.Case, async: true

  alias Caudata.UI.LogsSelection
  alias Caudata.UI.RowLayout
  alias ExRatatui.Style
  alias ExRatatui.Text.Span

  describe "RowLayout" do
    test "wrap: true binary search matches linear offsets and log_to_row_range is O(1)" do
      lines = [
        %{message: "short"},
        %{message: String.duplicate("a", 25)},
        %{message: "mid"},
        %{message: String.duplicate("b", 40)}
      ]

      layout = RowLayout.build(lines, 10, wrap: true)
      # rows: [1, 3, 1, 4] => starts: {0, 1, 4, 5, 9}
      assert RowLayout.total_rows(layout) == 9
      assert RowLayout.log_to_row_range(layout, 0) == {0, 0}
      assert RowLayout.log_to_row_range(layout, 1) == {1, 3}
      assert RowLayout.log_to_row_range(layout, 2) == {4, 4}
      assert RowLayout.log_to_row_range(layout, 3) == {5, 8}

      assert RowLayout.row_to_log_offset(layout, 0) == {0, 0}
      assert RowLayout.row_to_log_offset(layout, 1) == {1, 0}
      assert RowLayout.row_to_log_offset(layout, 3) == {1, 2}
      assert RowLayout.row_to_log_offset(layout, 4) == {2, 0}
      assert RowLayout.row_to_log_offset(layout, 7) == {3, 2}
      assert RowLayout.row_to_log_offset(layout, 99) == {3, 0}
    end

    test "wrap: false gives O(1) layout with no prefix-sum tuple" do
      lines = [%{message: String.duplicate("x", 500)}, %{message: "short"}]
      layout = RowLayout.build(lines, 10, wrap: false)

      assert layout.starts == nil
      assert RowLayout.total_rows(layout) == 2
      assert RowLayout.row_to_log_offset(layout, 1) == {1, 0}
      assert RowLayout.log_to_row_range(layout, 1) == {1, 1}
    end

    test "incremental extend via seq_range matches full rebuild with and without front eviction" do
      base_lines = [
        %{message: "short"},
        %{message: String.duplicate("a", 25)},
        %{message: "mid"}
      ]

      scope = {"srv", "c1", 42}

      l1 =
        RowLayout.build(base_lines, 10,
          wrap: true,
          cache_key: {:test_seq, 0, 2},
          seq_range: {0, 2, scope}
        )

      assert l1.starts == {0, 1, 4, 5}

      # Append 1 line (no eviction): seq 0..3
      grown = base_lines ++ [%{message: String.duplicate("b", 40)}]

      l2 =
        RowLayout.build(grown, 10,
          wrap: true,
          cache_key: {:test_seq, 0, 3},
          seq_range: {0, 3, scope}
        )

      expected2 = RowLayout.build(grown, 10, wrap: true, cache_key: {:full_2})
      assert l2.starts == expected2.starts
      assert l2.total_rows == expected2.total_rows

      # Advance window with front eviction (drop 2 lines, append 1): seq 2..4
      shifted = Enum.drop(grown, 2) ++ [%{message: String.duplicate("c", 12)}]

      l3 =
        RowLayout.build(shifted, 10,
          wrap: true,
          cache_key: {:test_seq, 2, 4},
          seq_range: {2, 4, scope}
        )

      expected3 = RowLayout.build(shifted, 10, wrap: true, cache_key: {:full_3})
      assert l3.starts == expected3.starts
      assert l3.total_rows == expected3.total_rows
    end
  end

  describe "LogsSelection" do
    test "apply_char_selection splits spans preserving foreground styles" do
      spans = [
        Span.new("INFO ", style: %Style{fg: :green}),
        Span.new("user=alice", style: %Style{fg: :cyan})
      ]

      bounds = LogsSelection.char_range_bounds({0, 3}, {0, 8}, true)
      highlighted = LogsSelection.apply_char_selection(spans, 0, 0, bounds, {:indexed, 24})

      assert LogsSelection.spans_text(highlighted) == "INFO user=alice"

      assert Enum.any?(
               highlighted,
               &(&1.content == "O " and &1.style.fg == :green and &1.style.bg == {:indexed, 24})
             )

      assert Enum.any?(
               highlighted,
               &(&1.content == "user" and &1.style.fg == :cyan and &1.style.bg == {:indexed, 24})
             )

      assert Enum.any?(highlighted, &(&1.content == "=alice" and &1.style.bg == nil))
    end

    test "slice_spans_horizontal drops scroll_x and clips to max_width" do
      spans = [
        Span.new("01234", style: %Style{fg: :green}),
        Span.new("56789abcdef", style: %Style{fg: :yellow})
      ]

      sliced = LogsSelection.slice_spans_horizontal(spans, 3, 6)
      assert LogsSelection.spans_text(sliced) == "345678"
      assert Enum.map(sliced, &{&1.content, &1.style.fg}) == [{"34", :green}, {"5678", :yellow}]
    end

    test "smart_token_bounds prioritizes UUID, URL, IP, path, key=val, and word" do
      uuid = "550e8400-e29b-41d4-a716-446655440000"

      assert LogsSelection.smart_token_bounds("id=#{uuid} ok", 6) ==
               {3, 3 + String.length(uuid) - 1}

      url = "https://example.com/a/b?x=1"

      assert LogsSelection.smart_token_bounds("GET #{url} 200", 10) ==
               {4, 4 + String.length(url) - 1}

      assert LogsSelection.smart_token_bounds("from 10.20.30.40:8080 ok", 7) == {5, 20}
      assert LogsSelection.smart_token_bounds("path=/api/v1/users ok", 8) == {5, 17}
      assert LogsSelection.smart_token_bounds("user=\"alice\" ok", 7) == {6, 10}
      assert LogsSelection.smart_token_bounds("hello world", 1) == {0, 4}
    end

    test "scrollbar_thumb and scrollbar_pos_for_thumb round-trip cleanly" do
      {top, h} = LogsSelection.scrollbar_thumb(20, 200, 0)
      assert top == 0
      assert h == 2
      assert LogsSelection.scrollbar_pos_for_thumb(20, 200, 0) == 0
      assert LogsSelection.scrollbar_pos_for_thumb(20, 200, 18) == 180
      assert LogsSelection.scrollbar_pos_for_thumb(20, 200, 9) in 80..100
    end

    test "build_scroll_marks prioritizes error > warn > search" do
      logs =
        [
          %{is_err: false, severity: 2, message: "info"},
          %{is_err: false, severity: 3, message: "warn"},
          %{is_err: true, severity: 4, message: "error"}
        ] ++ Enum.map(1..37, fn i -> %{is_err: false, severity: 2, message: "ok #{i}"} end)

      marks = LogsSelection.build_scroll_marks(logs, 10, true, fn e -> {e.is_err, e.severity} end)
      assert marks[0].kind == :error
      assert marks[0].first_idx == 2
      assert marks[5].kind == :search
    end

    test "apply_search_highlight highlights literal and regex matches with yellow bg and black fg" do
      spans = [
        Span.new("INFO ", style: %Style{fg: :green}),
        Span.new("err_one and err_two", style: %Style{fg: :white})
      ]

      # No match returns identical list
      assert LogsSelection.apply_search_highlight(spans, "nope") == spans
      assert LogsSelection.apply_search_highlight(spans, nil) == spans
      assert LogsSelection.apply_search_highlight(spans, "") == spans

      lit = LogsSelection.apply_search_highlight(spans, "err")
      assert LogsSelection.spans_text(lit) == "INFO err_one and err_two"

      err_spans = Enum.filter(lit, &(&1.content == "err"))
      assert length(err_spans) == 2
      assert Enum.all?(err_spans, &(&1.style.bg == :yellow and &1.style.fg == :black))

      re = LogsSelection.apply_search_highlight(spans, ~r/err_\w+/)
      matched = Enum.filter(re, &(&1.style.bg == :yellow and &1.style.fg == :black))
      assert Enum.map(matched, & &1.content) == ["err_one", "err_two"]

      # Char selection takes precedence over search highlight to avoid black-on-blue text
      bounds = LogsSelection.char_range_bounds({0, 5}, {0, 11}, true)

      selected_then_hl =
        spans
        |> LogsSelection.apply_char_selection(0, 0, bounds, {:indexed, 24})
        |> LogsSelection.apply_search_highlight("err", {:indexed, 24})

      err_one_span = Enum.find(selected_then_hl, &(&1.content == "err_one"))
      assert err_one_span.style.bg == {:indexed, 24}
      assert err_one_span.style.fg == :white

      err_two_span = Enum.find(selected_then_hl, &(&1.content == "err"))
      assert err_two_span.style.bg == :yellow
      assert err_two_span.style.fg == :black
    end

    test "tuple-based word matching handles boundaries at start, middle, and end" do
      assert LogsSelection.smart_token_bounds("alpha beta gamma", 0) == {0, 4}
      assert LogsSelection.smart_token_bounds("alpha beta gamma", 7) == {6, 9}
      assert LogsSelection.smart_token_bounds("alpha beta gamma", 15) == {11, 15}
      assert LogsSelection.smart_token_bounds("a   b", 2) == {1, 3}
    end
  end
end
