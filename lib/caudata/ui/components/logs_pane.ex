defmodule Caudata.UI.Components.LogsPane do
  @moduledoc """
  Renders the main logs panel and delegates its keyboard events to `LogsPane.EventHandler`.
  Publishes render-time geometry and a compact `row_map` for O(1) mouse hit-testing.
  """
  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Popup
  alias ExRatatui.Widgets.Scrollbar

  alias Caudata.UI.Cache
  alias Caudata.UI.Components.LogsPane.EventHandler
  alias Caudata.UI.LogFormatter
  alias Caudata.UI.LogsSelection
  alias Caudata.UI.RowLayout
  alias Caudata.UI.ViewHelper

  @render_meta_key :logs_pane_render_meta

  @doc """
  Main render function for the logs pane.
  """
  def render(state, logs_area) do
    selected_profile = Enum.find(state.profiles, fn p -> p.id == state.selected_profile_id end)

    cond do
      selected_profile && not Map.get(selected_profile, :enabled, true) ->
        Process.delete(@render_meta_key)
        render_disabled_pane(state, selected_profile, logs_area)

      selected_profile ->
        render_active_pane(state, logs_area, selected_profile)

      true ->
        Process.delete(@render_meta_key)
        render_empty_pane(state, logs_area)
    end
  end

  @doc """
  Delegates keyboard events to the Event Handler.
  """
  def handle_key(key, key_data, model) do
    EventHandler.handle_key(key, key_data, model)
  end

  @doc """
  Returns the render-time metadata (`row_map`, geometry, scrollbar state, marks)
  if it matches the current `state` fingerprint, otherwise `nil`.
  """
  def render_meta_for(state) do
    case Process.get(@render_meta_key) do
      %{fingerprint: fp} = meta ->
        if fp == meta_fingerprint(state, Map.get(state, :logs_count)), do: meta, else: nil

      _ ->
        nil
    end
  end

  @doc """
  Returns the formatted plain display text for a log entry (excluding prefix/timestamp gutter).
  """
  def formatted_line_text(%{message: msg}), do: formatted_line_text(msg)

  def formatted_line_text(line) when is_binary(line) do
    {spans, _is_err, _level} = LogFormatter.format_line_with_meta(line)
    LogsSelection.spans_text(spans)
  end

  def formatted_line_text(_), do: ""

  @doc """
  Computes cached scrollbar marks for `displayed_logs` at `track_h` without
  allocating formatted `%Span{}` structs for off-screen rows.
  """
  def cached_scroll_marks(displayed_logs, track_h, state, total_count \\ nil) do
    filter_active? =
      Map.get(state, :filter_regex, "") != "" and not Map.get(state, :filter_error, false)

    level_filter = Map.get(state, :log_level_filter, :all)
    total = total_count || length(displayed_logs)

    key = {
      track_h,
      Map.get(state, :selected_profile_id),
      Map.get(state, :selected_container_id),
      Map.get(state, :logs_stream_gen),
      Map.get(state, :logs_first_seq),
      Map.get(state, :logs_last_seq),
      total,
      Map.get(state, :filter_regex, ""),
      level_filter
    }

    Cache.fetch_latest(:logs_scroll_marks, key, fn ->
      LogsSelection.build_scroll_marks(
        displayed_logs,
        track_h,
        filter_active?,
        &fast_entry_severity/1
      )
    end)
  end

  # ── Private Rendering Helpers ───────────────────────────────────────

  defp render_disabled_pane(state, selected_profile, logs_area) do
    active_panel = Map.get(state, :active_panel, :sidebar)
    is_active = active_panel == :logs or Map.get(state, :logs_full_screen, false)
    border_color = if is_active, do: :cyan, else: :dark_gray
    title_prefix = if is_active, do: " [3]", else: " "

    outer = %Block{
      title: "#{title_prefix}Logs: #{selected_profile.id} (disabled) ",
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: border_color}
    }

    inner_area = ViewHelper.inner_rect(logs_area)

    logs_widget = %Paragraph{
      text: [
        Line.new([Span.new("This server is currently disabled.")]),
        Line.new([Span.new("Enable it in Settings [s] to connect and view logs.")])
      ],
      alignment: :center
    }

    {outer, [{logs_widget, inner_area}]}
  end

  defp render_empty_pane(state, logs_area) do
    active_panel = Map.get(state, :active_panel, :sidebar)
    is_active = active_panel == :logs or Map.get(state, :logs_full_screen, false)
    border_color = if is_active, do: :cyan, else: :dark_gray
    title_prefix = if is_active, do: " [3]", else: " "

    outer = %Block{
      title: "#{title_prefix}Caudata Logs ",
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: border_color}
    }

    inner_area = ViewHelper.inner_rect(logs_area)

    logs_widget = %Paragraph{
      text: [
        Line.new([Span.new("No active server target.")]),
        Line.new([Span.new("Press [a] to add a server from ~/.ssh/config or manually.")])
      ],
      alignment: :center
    }

    {outer, [{logs_widget, inner_area}]}
  end

  defp render_active_pane(state, logs_area, selected_profile) do
    active_panel = Map.get(state, :active_panel, :sidebar)
    is_active = active_panel == :logs or Map.get(state, :logs_full_screen, false)
    border_color = if is_active, do: :cyan, else: :dark_gray
    title_prefix = if is_active, do: " [3]", else: " "

    inner_area = ViewHelper.inner_rect(logs_area)
    inner_width = inner_area.width
    displayed_logs = ViewHelper.get_displayed_logs(state)

    {logs_content_rect, extra_widgets} =
      if state.mode == :searching or state.filter_regex != "" do
        [content_rect, logs_filter_divider_rect, logs_filter_rect] =
          Layout.split(inner_area, :vertical, [
            {:min, 0},
            {:length, 1},
            {:length, 1}
          ])

        filter_widget = render_filter_widget(state)

        divider_widget = %Paragraph{
          text: String.duplicate("─", logs_filter_divider_rect.width),
          style: %Style{fg: :dark_gray}
        }

        {content_rect,
         [
           {divider_widget, logs_filter_divider_rect},
           {filter_widget, logs_filter_rect}
         ]}
      else
        {inner_area, []}
      end

    viewport_height = max(1, logs_content_rect.height)
    show_timestamps = Map.get(state, :show_timestamps, false)
    prefix_width = if show_timestamps, do: 22, else: 2
    wrap? = ViewHelper.logs_wrap?(state)
    scroll_x = if wrap?, do: 0, else: max(0, Map.get(state, :logs_scroll_x, 0))
    wrap_width = max(1, inner_width - prefix_width)

    layout = ViewHelper.build_row_layout(state, displayed_logs, wrap_width)
    total_count = layout.count
    total_wrapped_lines = RowLayout.total_rows(layout)

    visible_buffer = 10
    max_scroll = max(0, total_wrapped_lines - viewport_height)

    {start_idx, take_count, paragraph_scroll_y} =
      case state.logs_scroll_y do
        :bottom ->
          cnt = viewport_height + visible_buffer
          st = max(0, total_count - cnt)
          {st, cnt, :bottom}

        val when is_integer(val) ->
          target_line = val |> max(0) |> min(max_scroll)
          {idx, line_offset} = RowLayout.row_to_log_offset(layout, target_line)
          {min(idx, max(0, total_count - 1)), viewport_height + visible_buffer, line_offset}
      end

    visible_logs = Enum.slice(displayed_logs, start_idx, take_count)

    # Build wrapped (or horizontally sliced) rows for ONLY the visible window slice
    {wrapped_with_meta, effective_scroll_x, max_scroll_x} =
      if wrap? do
        rows =
          visible_logs
          |> Enum.with_index(start_idx)
          |> Enum.flat_map(fn {%{timestamp: ts, stream: _stream, message: line}, idx} ->
            {wrapped_chunks, is_err} = get_wrapped_line_chunks(line, wrap_width)
            chunks_with_cols = attach_chunk_cols(wrapped_chunks, 0, [])
            prefix_span = error_prefix_span(is_err)

            Enum.with_index(chunks_with_cols)
            |> Enum.map(fn {{chunk_spans, seg_start_col}, chunk_idx} ->
              {prefix_span, ts, chunk_idx, chunk_spans, idx, seg_start_col}
            end)
          end)

        {rows, 0, 0}
      else
        formatted =
          visible_logs
          |> Enum.with_index(start_idx)
          |> Enum.map(fn {%{timestamp: ts, stream: _stream, message: line}, idx} ->
            {spans, is_err, _level} = LogFormatter.format_line_with_meta(line)

            full_len =
              Enum.reduce(spans, 0, fn %Span{content: c}, sum -> sum + String.length(c) end)

            {ts, spans, is_err, idx, full_len}
          end)

        max_len =
          Enum.reduce(formatted, 0, fn {_, _, _, _, len}, acc -> max(acc, len) end)

        max_sx = max(0, max_len - wrap_width)
        eff_sx = min(scroll_x, max_sx)

        rows =
          Enum.map(formatted, fn {ts, spans, is_err, idx, _full_len} ->
            sliced = LogsSelection.slice_spans_horizontal(spans, eff_sx, wrap_width)
            {error_prefix_span(is_err), ts, 0, sliced, idx, eff_sx}
          end)

        {rows, eff_sx, max_sx}
      end

    selection_kind = Map.get(state, :selection_kind, :line)

    selection_range =
      if selection_kind == :line, do: ViewHelper.get_selection_range(state), else: nil

    char_bounds =
      if selection_kind == :char, do: ViewHelper.get_char_selection_bounds(state), else: nil

    search_matcher = ViewHelper.active_search_matcher(state)

    log_lines =
      build_log_lines(
        wrapped_with_meta,
        state,
        selection_kind,
        selection_range,
        char_bounds,
        search_matcher,
        show_timestamps
      )

    title =
      build_title(
        state,
        selected_profile,
        selection_kind,
        selection_range,
        char_bounds,
        title_prefix,
        effective_scroll_x
      )

    outer = %Block{
      title: title,
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: border_color}
    }

    wrapped_lines_count = length(wrapped_with_meta)

    scroll_y =
      case paragraph_scroll_y do
        :bottom -> max(0, wrapped_lines_count - viewport_height)
        val when is_integer(val) -> min(val, max(0, wrapped_lines_count - 1))
      end

    logs_widget = %Paragraph{
      text: log_lines,
      scroll: {scroll_y, 0}
    }

    scrollbar_visible? = total_wrapped_lines > viewport_height

    current_scroll_pos =
      case state.logs_scroll_y do
        :bottom -> max_scroll
        val when is_integer(val) -> val |> max(0) |> min(max_scroll)
      end

    {scrollbar_widgets, scrollbar_meta} =
      if scrollbar_visible? do
        scrollbar_widget = %Scrollbar{
          orientation: :vertical_right,
          content_length: max(1, max_scroll),
          position: current_scroll_pos,
          viewport_content_length: viewport_height,
          thumb_style: %Style{fg: :cyan},
          track_style: %Style{fg: :dark_gray}
        }

        sb_rect = %Rect{
          x: logs_content_rect.x + max(0, logs_content_rect.width - 1),
          y: logs_content_rect.y,
          width: 1,
          height: viewport_height
        }

        {thumb_top, thumb_h} =
          LogsSelection.scrollbar_thumb(viewport_height, total_wrapped_lines, current_scroll_pos)

        marks = cached_scroll_marks(displayed_logs, viewport_height, state, total_count)

        mark_widgets =
          Enum.map(marks, fn {row, mark} ->
            on_thumb? = row >= thumb_top and row < thumb_top + thumb_h
            {glyph, style} = LogsSelection.mark_glyph_and_style(mark, on_thumb?)

            widget = %Paragraph{
              text: [Line.new([Span.new(glyph, style: style)])]
            }

            {widget, %Rect{x: sb_rect.x, y: sb_rect.y + row, width: 1, height: 1}}
          end)

        {[{scrollbar_widget, logs_content_rect} | mark_widgets],
         %{
           visible: true,
           rect: sb_rect,
           thumb_top: thumb_top,
           thumb_h: thumb_h,
           total_rows: total_wrapped_lines,
           max_scroll: max_scroll,
           marks: marks
         }}
      else
        {[],
         %{
           visible: false,
           rect: nil,
           thumb_top: 0,
           thumb_h: 0,
           total_rows: total_wrapped_lines,
           max_scroll: 0,
           marks: %{}
         }}
      end

    # Publish render-time row_map and geometry for O(1) mouse hit-testing
    row_map =
      wrapped_with_meta
      |> Enum.slice(scroll_y, viewport_height)
      |> Enum.map(fn {_prefix, _ts, _chunk_idx, _spans, raw_idx, seg_start_col} ->
        {raw_idx, seg_start_col}
      end)
      |> List.to_tuple()

    Process.put(@render_meta_key, %{
      fingerprint: meta_fingerprint(state, Map.get(state, :logs_count)),
      logs_area: logs_area,
      content_rect: logs_content_rect,
      prefix_width: prefix_width,
      wrap_width: wrap_width,
      wrap: wrap?,
      scroll_x: effective_scroll_x,
      max_scroll_x: max_scroll_x,
      current_scroll: current_scroll_pos,
      max_scroll: max_scroll,
      total_rows: total_wrapped_lines,
      total_count: total_count,
      viewport_height: viewport_height,
      row_map: row_map,
      scrollbar: scrollbar_meta
    })

    content = [{logs_widget, logs_content_rect} | scrollbar_widgets] ++ extra_widgets
    {outer, content}
  end

  defp attach_chunk_cols([], _col, acc), do: Enum.reverse(acc)

  defp attach_chunk_cols([spans | rest], col, acc) do
    chunk_len =
      Enum.reduce(spans, 0, fn %Span{content: c}, sum -> sum + String.length(c) end)

    attach_chunk_cols(rest, col + chunk_len, [{spans, col} | acc])
  end

  defp build_log_lines(
         wrapped_with_meta,
         state,
         selection_kind,
         selection_range,
         char_bounds,
         search_matcher,
         show_timestamps
       ) do
    selecting? = state.mode == :selecting

    Enum.map(wrapped_with_meta, fn {prefix_span, ts, chunk_idx, chunk_spans, raw_idx,
                                    seg_start_col} ->
      rendered_spans =
        if selecting? and selection_kind == :char and char_bounds != nil do
          LogsSelection.apply_char_selection(
            chunk_spans,
            raw_idx,
            seg_start_col,
            char_bounds,
            {:indexed, 24}
          )
        else
          chunk_spans
        end

      rendered_spans =
        if search_matcher != nil do
          skip_bg =
            if selecting? and selection_kind == :char and char_bounds != nil,
              do: {:indexed, 24},
              else: nil

          LogsSelection.apply_search_highlight(rendered_spans, search_matcher, skip_bg)
        else
          rendered_spans
        end

      final_spans =
        if show_timestamps do
          ts_span =
            if chunk_idx == 0 and ts do
              Span.new(format_docker_timestamp(ts) <> " ", style: %Style{fg: :dark_gray})
            else
              Span.new(String.duplicate(" ", 20), style: %Style{})
            end

          [prefix_span, ts_span | rendered_spans]
        else
          [prefix_span | rendered_spans]
        end

      line_style =
        if selecting? and selection_kind == :line do
          cond do
            raw_idx == state.visual_cursor -> %Style{bg: {:indexed, 67}}
            selection_range != nil and raw_idx in selection_range -> %Style{bg: {:indexed, 24}}
            true -> %Style{}
          end
        else
          %Style{}
        end

      Line.new(final_spans, style: line_style)
    end)
  end

  defp build_title(
         state,
         selected_profile,
         selection_kind,
         selection_range,
         char_bounds,
         title_prefix,
         effective_scroll_x
       ) do
    base =
      if state.selected_container_id do
        containers = Map.get(state.containers, selected_profile.id, [])

        container =
          Enum.find(containers, &(to_string(&1.id) == to_string(state.selected_container_id)))

        container_name =
          if container,
            do: container.name,
            else: Map.get(state, :selected_container_name) || state.selected_container_id

        "#{title_prefix}Logs: #{selected_profile.id} (container: #{container_name})"
      else
        "#{title_prefix}Logs: #{selected_profile.id}"
      end

    visual_suffix =
      cond do
        state.mode == :selecting and selection_kind == :char and char_bounds != nil ->
          {{lo_idx, _}, {hi_idx, _}} = char_bounds
          count = hi_idx - lo_idx + 1
          "[CHAR: #{count}L]"

        state.mode == :selecting and selection_range != nil ->
          count = Enum.count(selection_range)
          "[VISUAL: #{count} lines]"

        state.mode == :selecting and is_integer(state.visual_cursor) ->
          "[CURSOR: line #{state.visual_cursor + 1}]"

        true ->
          ""
      end

    freeze_suffix = if Map.get(state, :freeze, false), do: "[PAUSED]", else: ""

    wrap_suffix =
      cond do
        ViewHelper.logs_wrap?(state) -> ""
        effective_scroll_x > 0 -> "[NO-WRAP col +#{effective_scroll_x}]"
        true -> "[NO-WRAP]"
      end

    new_logs_count = Map.get(state, :new_logs_since_pin, 0)

    new_suffix =
      if new_logs_count > 0 and
           (state.logs_scroll_y != :bottom or state.mode == :selecting) do
        "[+#{new_logs_count} new]"
      else
        ""
      end

    level_suffix =
      case Map.get(state, :log_level_filter, :all) do
        :all -> ""
        lvl -> "[Level: #{String.upcase(to_string(lvl))}]"
      end

    parts =
      [visual_suffix, freeze_suffix, new_suffix, wrap_suffix, level_suffix]
      |> Enum.filter(&(&1 != ""))

    case parts do
      [] -> base <> " "
      list -> base <> " " <> Enum.join(list, " ") <> " "
    end
  end

  defp render_filter_widget(state) do
    cond do
      state.mode == :searching ->
        fg = if state.filter_error, do: :red, else: :cyan

        %Paragraph{
          text: [
            Line.new([
              Span.new(" Filter (regex): /", style: %Style{fg: fg, modifiers: [:bold]}),
              Span.new(state.filter_regex, style: %Style{fg: :white}),
              if(state.filter_error,
                do: Span.new(" (invalid regex)", style: %Style{fg: :red}),
                else: Span.new("")
              )
            ])
          ]
        }

      state.filter_regex != "" ->
        %Paragraph{
          text: [
            Line.new([
              Span.new(" Filter active: /", style: %Style{fg: :green}),
              Span.new(state.filter_regex, style: %Style{fg: :white}),
              Span.new(" (Press Esc to clear)", style: %Style{fg: :dark_gray})
            ])
          ]
        }

      true ->
        nil
    end
  end

  defp get_wrapped_line_chunks(line, wrap_width) do
    Cache.fetch(:fmt_wrapped_chunks, {line, wrap_width}, fn ->
      {spans, is_err_level, _level} = LogFormatter.format_line_with_meta(line)
      wrapped_chunks = ViewHelper.wrap_spans(spans, wrap_width)
      {wrapped_chunks, is_err_level}
    end)
  end

  @doc """
  Fast zero-allocation severity classifier shared by scroll marks and error jumping (`e`/`E`).
  """
  def fast_entry_severity(%{is_err: is_err, severity: sev})
      when not is_nil(is_err) and not is_nil(sev),
      do: {is_err, sev}

  def fast_entry_severity(%{message: msg}) when is_binary(msg), do: fast_line_severity(msg)
  def fast_entry_severity(line) when is_binary(line), do: fast_line_severity(line)
  def fast_entry_severity(_), do: {false, 0}

  @doc """
  Renders the pretty-printed JSON / formatted log detail popup (`modal_type: :log_detail`).
  """
  def render_detail_modal(state) do
    entry = Map.get(state, :log_detail_entry) || %{timestamp: nil, stream: :stdout, message: ""}
    scroll_y = max(0, Map.get(state, :log_detail_scroll_y, 0))
    width = Map.get(state, :width, 80)
    height = Map.get(state, :height, 24)
    inner_width = max(20, div(width * 85, 100) - 4)
    inner_height = max(1, div(height * 80, 100) - 4)

    {body_lines, mode_label} = build_detail_lines(entry, inner_width)
    total_lines = length(body_lines)
    clamped_scroll = min(scroll_y, max(0, total_lines - inner_height))
    visible = Enum.slice(body_lines, clamped_scroll, inner_height)

    ts_label =
      case Map.get(entry, :timestamp) do
        ts when is_binary(ts) and ts != "" -> format_docker_timestamp(ts)
        _ -> "N/A"
      end

    stream_label = entry |> Map.get(:stream, :stdout) |> to_string() |> String.upcase()

    header = [
      Line.new([
        Span.new(" Time: ", style: %Style{fg: :dark_gray}),
        Span.new(ts_label, style: %Style{fg: :cyan}),
        Span.new("  Stream: ", style: %Style{fg: :dark_gray}),
        Span.new(stream_label,
          style: %Style{fg: if(stream_label == "STDERR", do: :red, else: :green)}
        ),
        Span.new("  [#{mode_label}]", style: %Style{fg: :magenta, modifiers: [:bold]}),
        Span.new("  Line #{clamped_scroll + 1}/#{max(1, total_lines)}",
          style: %Style{fg: :dark_gray}
        )
      ]),
      Line.new([Span.new(String.duplicate("─", inner_width), style: %Style{fg: :dark_gray})])
    ]

    popup = %Popup{
      content: %Paragraph{text: header ++ visible},
      block: %Block{
        title: " Log Entry Detail ",
        borders: [:all],
        border_type: :rounded
      },
      percent_width: 85,
      percent_height: 80
    }

    [popup]
  end

  @doc """
  Handles key events when `:log_detail` popup is active.
  """
  def handle_detail_modal_key(key, key_data, model) do
    norm_key = if key == :char, do: Map.get(key_data, :char), else: key
    entry = Map.get(model, :log_detail_entry) || %{message: ""}
    scroll_y = max(0, Map.get(model, :log_detail_scroll_y, 0))
    width = Map.get(model, :width, 80)
    height = Map.get(model, :height, 24)
    inner_width = max(20, div(width * 85, 100) - 4)
    inner_height = max(1, div(height * 80, 100) - 4)
    {body_lines, _label} = build_detail_lines(entry, inner_width)
    max_scroll = max(0, length(body_lines) - inner_height)

    case norm_key do
      k when k in [:escape, :esc, "q", "Q", :enter] ->
        {%{model | modal_visible: false}, []}

      k when k in [:down, "j", "J"] ->
        {Map.put(model, :log_detail_scroll_y, min(max_scroll, scroll_y + 1)), []}

      k when k in [:up, "k", "K"] ->
        {Map.put(model, :log_detail_scroll_y, max(0, scroll_y - 1)), []}

      k when k in [:page_down, :pagedown] ->
        {Map.put(model, :log_detail_scroll_y, min(max_scroll, scroll_y + inner_height)), []}

      k when k in [:page_up, :pageup] ->
        {Map.put(model, :log_detail_scroll_y, max(0, scroll_y - inner_height)), []}

      k when k in [:home, "g"] ->
        {Map.put(model, :log_detail_scroll_y, 0), []}

      k when k in [:end, "G"] ->
        {Map.put(model, :log_detail_scroll_y, max_scroll), []}

      k when k in ["y", "Y"] ->
        text = detail_copy_text(entry)

        msg =
          case ViewHelper.copy_to_clipboard(text) do
            :ok -> "Copied log detail to clipboard!"
            {:error, _} -> "Failed to copy to clipboard"
          end

        {Map.put(model, :notification, {msg, 25}), []}

      _ ->
        {model, []}
    end
  end

  @doc """
  Builds formatted popup lines (`{lines, "JSON" | "TEXT"}`) for a log entry.
  """
  def build_detail_lines(entry, inner_width) do
    Cache.fetch_latest(:log_detail_lines, {entry, inner_width}, fn ->
      msg = Map.get(entry, :message, "") |> to_string()

      case decode_embedded_json(msg) do
        {:ok, prefix, parsed} ->
          json_lines = Caudata.UI.Components.ContainerInspectModal.format_raw_json(parsed)

          prefix_lines =
            if String.trim(prefix) != "" do
              [
                Line.new([Span.new(String.trim(prefix), style: %Style{fg: :dark_gray})]),
                Line.new([])
              ]
            else
              []
            end

          {prefix_lines ++ json_lines, "JSON"}

        :none ->
          {spans, _is_err, _level} = LogFormatter.format_line_with_meta(msg)

          lines =
            spans
            |> ViewHelper.wrap_spans(inner_width)
            |> Enum.map(&Line.new/1)

          {lines, "TEXT"}
      end
    end)
  end

  defp detail_copy_text(entry) do
    msg = Map.get(entry, :message, "") |> to_string()

    case decode_embedded_json(msg) do
      {:ok, _prefix, parsed} -> Jason.encode!(parsed, pretty: true)
      :none -> msg
    end
  end

  defp decode_embedded_json(msg) do
    trimmed = String.trim(msg)

    cond do
      String.starts_with?(trimmed, "{") and String.ends_with?(trimmed, "}") ->
        case Jason.decode(trimmed) do
          {:ok, parsed} -> {:ok, "", parsed}
          _ -> :none
        end

      String.contains?(trimmed, "{") and String.ends_with?(trimmed, "}") ->
        case :binary.match(trimmed, "{") do
          {idx, _len} ->
            prefix = binary_part(trimmed, 0, idx)
            json_part = binary_part(trimmed, idx, byte_size(trimmed) - idx)

            case Jason.decode(json_part) do
              {:ok, parsed} -> {:ok, prefix, parsed}
              _ -> :none
            end

          :nomatch ->
            :none
        end

      true ->
        :none
    end
  end

  defp error_prefix_span(true),
    do: Span.new("┃ ", style: %Style{fg: :red, modifiers: [:bold]})

  defp error_prefix_span(false), do: Span.new("  ", style: %Style{})

  # Zero-allocation binary scan for scrollbar mark classification (avoids running
  # the full Rust span-building parser across 10,000 off-screen lines on cache miss).
  # Matches explicit level/severity fields and uppercase tags rather than bare "error"
  # keys so JSON logs with "error":null or "error":false do not false-positive.
  @err_patterns [
    "\"level\":\"error\"",
    "\"level\": \"error\"",
    "\"level\":\"fatal\"",
    "\"level\": \"fatal\"",
    "\"level\":\"crit\"",
    "\"level\": \"crit\"",
    "\"level\":\"critical\"",
    "\"level\": \"critical\"",
    "\"severity\":\"error\"",
    "\"severity\": \"error\"",
    "\"severity\":\"fatal\"",
    "\"severity\": \"fatal\"",
    "ERROR",
    "FATAL",
    "CRIT",
    "PANIC",
    "level=error",
    "level=fatal",
    "level=crit"
  ]
  @warn_patterns [
    "\"level\":\"warn\"",
    "\"level\": \"warn\"",
    "\"level\":\"warning\"",
    "\"level\": \"warning\"",
    "\"severity\":\"warn\"",
    "\"severity\": \"warn\"",
    "WARN",
    "level=warn"
  ]

  defp fast_line_severity(msg) do
    cond do
      :binary.match(msg, @err_patterns) != :nomatch -> {true, 4}
      :binary.match(msg, @warn_patterns) != :nomatch -> {false, 3}
      true -> {false, 0}
    end
  end

  defp format_docker_timestamp(ts) when is_binary(ts) do
    ts
    |> String.slice(0, 19)
    |> String.replace("T", " ")
  end

  defp format_docker_timestamp(_), do: String.duplicate(" ", 19)

  defp meta_fingerprint(state, logs_count) do
    first_seq = Map.get(state, :logs_first_seq)
    last_seq = Map.get(state, :logs_last_seq)

    raw_len =
      cond do
        is_integer(first_seq) and is_integer(last_seq) ->
          max(0, last_seq - first_seq + 1)

        is_integer(logs_count) and logs_count > 0 ->
          logs_count

        true ->
          length(Map.get(state, :logs, []))
      end

    {
      Map.get(state, :width, 80),
      Map.get(state, :height, 24),
      Map.get(state, :logs_full_screen, false),
      Map.get(state, :show_timestamps, false),
      ViewHelper.logs_wrap?(state),
      Map.get(state, :logs_scroll_x, 0),
      state.logs_scroll_y,
      Map.get(state, :selected_profile_id),
      Map.get(state, :selected_container_id),
      Map.get(state, :logs_first_seq),
      Map.get(state, :logs_last_seq),
      raw_len,
      Map.get(state, :filter_regex, ""),
      Map.get(state, :log_level_filter, :all),
      state.mode == :searching
    }
  end
end
