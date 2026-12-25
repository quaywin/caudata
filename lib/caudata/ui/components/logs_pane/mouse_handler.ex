defmodule Caudata.UI.Components.LogsPane.MouseHandler do
  @moduledoc """
  Handles mouse events (scroll wheel, click, drag selection) for Caudata's Logs Pane.
  Maps screen mouse coordinates (x, y) to log line indices and integrates with Visual Mode state.
  """

  alias Caudata.UI.Components.LogsPane
  alias Caudata.UI.KeyRegistry
  alias Caudata.UI.LogsSelection
  alias Caudata.UI.RowLayout
  alias Caudata.UI.ViewHelper
  alias ExRatatui.Layout.Rect

  @double_click_ms 350

  @doc """
  Computes the OSC 22 mouse pointer shape for the current mouse coordinates and state.
  """
  def pointer_shape_at(%ExRatatui.Event.Mouse{} = mouse, state) do
    cond do
      Map.get(state, :scrollbar_dragging, false) ->
        :grabbing

      Map.get(state, :modal_visible, false) ->
        :default

      mouse.y >= Map.get(state, :height, 24) - 1 ->
        :pointer

      true ->
        logs_area = get_logs_area(state)
        sidebar_area = get_sidebar_area(state)

        cond do
          inside_area?(mouse, logs_area) ->
            case scrollbar_hit_info(mouse, state, logs_area) do
              {:thumb, _meta, _rel_y} ->
                :grab

              {:track, _meta, _rel_y} ->
                :pointer

              :none ->
                if inside_area?(mouse, ViewHelper.inner_rect(logs_area)),
                  do: :text,
                  else: :default
            end

          inside_area?(mouse, sidebar_area) ->
            boxes = Caudata.UI.Components.Sidebar.layout_boxes(sidebar_area)

            if Enum.any?(boxes, fn b -> b && inside_area?(mouse, ViewHelper.inner_rect(b)) end) do
              :pointer
            else
              :default
            end

          true ->
            :default
        end
    end
  end

  @doc """
  Main entry point for handling %ExRatatui.Event.Mouse{} events.
  Routes mouse events using KeyRegistry.determine_context(state) as Single Source of Truth.
  """
  def handle_mouse(%ExRatatui.Event.Mouse{} = mouse, state) do
    context = KeyRegistry.determine_context(state)
    logs_area = get_logs_area(state)
    sidebar_area = get_sidebar_area(state)
    footer_y = Map.get(state, :height, 24) - 1

    cond do
      # 1. Left click on Footer Bar (available in all contexts)
      mouse.kind == "down" and mouse.button == "left" and mouse.y >= footer_y ->
        handle_footer_click(mouse, state)

      # 2. Modal Contexts: Route mouse events specifically within active modal dialogs
      context in [
        :help,
        :settings_input,
        :settings_service_search,
        :settings_tab,
        :container_action,
        :confirm_docker_action,
        :container_inspect,
        :level_filter,
        :log_detail
      ] or Map.get(state, :modal_visible, false) ->
        cond do
          mouse.kind == "down" and mouse.button == "left" ->
            handle_modal_click(context, mouse, state)

          mouse.kind in ["scroll_up", "scroll_down"] ->
            handle_modal_scroll(mouse.kind, context, state)

          true ->
            {state, []}
        end

      # 3. Main View Contexts (:normal, :selecting, :searching)
      true ->
        handle_main_view_mouse(mouse, state, logs_area, sidebar_area)
    end
  end

  defp handle_main_view_mouse(mouse, state, logs_area, sidebar_area) do
    cond do
      # Dragging scrollbar thumb takes priority even if pointer drifts horizontally
      mouse.kind == "drag" and mouse.button == "left" and
          Map.get(state, :scrollbar_dragging, false) ->
        handle_scrollbar_drag(mouse, state, logs_area)

      # Mouse up ends scrollbar or text drag
      mouse.kind == "up" and mouse.button == "left" ->
        handle_mouse_up(state)

      # Horizontal wheel scroll (No-Wrap mode or terminal horizontal wheel)
      mouse.kind in ["scroll_left", "scroll_right"] and inside_area?(mouse, logs_area) ->
        handle_horizontal_scroll(mouse.kind, state)

      mouse.kind in ["scroll_up", "scroll_down"] and horizontal_wheel_mod?(mouse) and
          inside_area?(mouse, logs_area) ->
        dir = if mouse.kind == "scroll_up", do: "scroll_left", else: "scroll_right"
        handle_horizontal_scroll(dir, state)

      # Handle mouse scroll up / down over logs area (or fullscreen)
      mouse.kind in ["scroll_up", "scroll_down"] and inside_area?(mouse, logs_area) ->
        handle_scroll(mouse.kind, state)

      # Handle mouse scroll up / down over sidebar area
      mouse.kind in ["scroll_up", "scroll_down"] and inside_area?(mouse, sidebar_area) ->
        handle_sidebar_scroll(mouse, state, sidebar_area)

      # Left click down inside Logs Pane: check scrollbar first, else char-level selection
      mouse.kind == "down" and mouse.button == "left" and inside_area?(mouse, logs_area) ->
        case scrollbar_hit_info(mouse, state, logs_area) do
          {:thumb, meta, rel_y} ->
            handle_scrollbar_thumb_down(meta, rel_y, state)

          {:track, meta, rel_y} ->
            handle_scrollbar_track_down(meta, rel_y, state)

          :none ->
            handle_mouse_down(mouse, state, logs_area)
        end

      # Left click down inside Sidebar: Select server or container under cursor
      mouse.kind == "down" and mouse.button == "left" and inside_area?(mouse, sidebar_area) ->
        handle_sidebar_click(mouse, state, sidebar_area)

      # Drag selection inside or through Logs Pane
      mouse.kind == "drag" and mouse.button == "left" and state.mode == :selecting ->
        handle_mouse_drag(mouse, state, logs_area)

      true ->
        {state, []}
    end
  end

  defp horizontal_wheel_mod?(%ExRatatui.Event.Mouse{modifiers: mods}) when is_list(mods) do
    Enum.any?(mods, fn m -> m in ["shift", "alt", :shift, :alt] end)
  end

  defp horizontal_wheel_mod?(_), do: false

  # ── Horizontal & Vertical Scroll Handling ────────────────────────────

  defp handle_horizontal_scroll(dir, state) do
    if ViewHelper.logs_wrap?(state) do
      {state, []}
    else
      cur_x = max(0, Map.get(state, :logs_scroll_x, 0))
      max_x = resolve_max_scroll_x(state)

      new_x =
        if dir == "scroll_left" do
          max(0, cur_x - 4)
        else
          min(max_x, cur_x + 4)
        end

      {state |> Map.put(:logs_scroll_x, new_x) |> Map.put(:active_panel, :logs), []}
    end
  end

  defp resolve_max_scroll_x(state) do
    case LogsPane.render_meta_for(state) do
      %{wrap: false, max_scroll_x: max_x} when is_integer(max_x) ->
        max_x

      _ ->
        displayed_logs = ViewHelper.get_displayed_logs(state)
        wrap_width = ViewHelper.get_logs_inner_width(state)
        viewport_h = ViewHelper.get_logs_pane_height(state)
        max_scroll = get_max_scroll(state, displayed_logs)
        cur_scroll = get_current_scroll(state, max_scroll)

        max_len =
          displayed_logs
          |> Enum.slice(cur_scroll, viewport_h + 10)
          |> Enum.reduce(0, fn entry, acc ->
            max(acc, entry |> LogsPane.formatted_line_text() |> String.length())
          end)

        max(0, max_len - wrap_width)
    end
  end

  defp handle_scroll("scroll_up", state) do
    displayed_logs = ViewHelper.get_displayed_logs(state)
    max_scroll = get_max_scroll(state, displayed_logs)
    current_scroll = get_current_scroll(state, max_scroll)

    new_scroll = max(0, current_scroll - 3)

    final_scroll =
      if state.logs_scroll_y == :bottom and new_scroll == max_scroll do
        :bottom
      else
        new_scroll
      end

    new_state =
      %{
        state
        | logs_scroll_y: final_scroll,
          active_panel: :logs,
          mode: :browsing,
          visual_anchor: nil,
          visual_cursor: nil
      }
      |> reset_drag_state()

    if final_scroll == 0 and current_scroll > 0 and state.logs_fetch_limit < 10000 and
         not state.loading_history do
      new_limit = min(state.logs_fetch_limit + 1000, 10000)

      load_state = %{
        new_state
        | logs_fetch_limit: new_limit,
          loading_history: true,
          logs_len_before_history_load: length(state.logs)
      }

      {load_state, [{:command, {:load_history, new_limit}}]}
    else
      {new_state, []}
    end
  end

  defp handle_scroll("scroll_down", %{logs_scroll_y: :bottom} = state) do
    {state, []}
  end

  defp handle_scroll("scroll_down", state) do
    displayed_logs = ViewHelper.get_displayed_logs(state)
    max_scroll = get_max_scroll(state, displayed_logs)
    current_scroll = get_current_scroll(state, max_scroll)

    new_scroll = min(max_scroll, current_scroll + 3)

    {final_scroll, new_since_pin} =
      if new_scroll >= max_scroll do
        {:bottom, 0}
      else
        {new_scroll, Map.get(state, :new_logs_since_pin, 0)}
      end

    {
      %{
        state
        | logs_scroll_y: final_scroll,
          active_panel: :logs,
          mode: :browsing,
          visual_anchor: nil,
          visual_cursor: nil
      }
      |> Map.put(:new_logs_since_pin, new_since_pin)
      |> reset_drag_state(),
      []
    }
  end

  # ── Interactive Scrollbar Handling ───────────────────────────────────

  defp scrollbar_hit_info(%ExRatatui.Event.Mouse{x: mx, y: my}, state, logs_area) do
    sb = resolve_scrollbar_meta(state, logs_area)

    case sb do
      %{visible: true, rect: %Rect{x: sx, y: sy, height: sh}, thumb_top: t_top, thumb_h: t_h}
      when mx == sx and my >= sy and my < sy + sh ->
        rel_y = my - sy

        if rel_y >= t_top and rel_y < t_top + t_h do
          {:thumb, sb, rel_y}
        else
          {:track, sb, rel_y}
        end

      _ ->
        :none
    end
  end

  defp resolve_scrollbar_meta(state, logs_area) do
    case LogsPane.render_meta_for(state) do
      %{scrollbar: sb} ->
        sb

      nil ->
        displayed_logs = ViewHelper.get_displayed_logs(state)
        inner = ViewHelper.inner_rect(logs_area)
        content_h = ViewHelper.get_logs_pane_height(state)
        layout = ViewHelper.build_row_layout(state, displayed_logs)
        total_rows = RowLayout.total_rows(layout)

        if total_rows > content_h do
          max_scroll = max(1, total_rows - content_h)
          cur = get_current_scroll(state, max_scroll)
          {thumb_top, thumb_h} = LogsSelection.scrollbar_thumb(content_h, total_rows, cur)

          sb_rect = %Rect{
            x: inner.x + max(0, inner.width - 1),
            y: inner.y,
            width: 1,
            height: content_h
          }

          %{
            visible: true,
            rect: sb_rect,
            thumb_top: thumb_top,
            thumb_h: thumb_h,
            total_rows: total_rows,
            max_scroll: max_scroll,
            marks: LogsPane.cached_scroll_marks(displayed_logs, content_h, state)
          }
        else
          %{
            visible: false,
            rect: nil,
            thumb_top: 0,
            thumb_h: 0,
            total_rows: total_rows,
            max_scroll: 0,
            marks: %{}
          }
        end
    end
  end

  defp handle_scrollbar_thumb_down(sb, rel_y, state) do
    grab_offset = rel_y - sb.thumb_top

    new_state =
      state
      |> Map.put(:active_panel, :logs)
      |> Map.put(:mode, :browsing)
      |> Map.put(:visual_anchor, nil)
      |> Map.put(:visual_cursor, nil)
      |> Map.put(:scrollbar_dragging, true)
      |> Map.put(:scrollbar_grab_offset, grab_offset)
      |> reset_drag_state()

    {new_state, []}
  end

  defp handle_scrollbar_track_down(sb, rel_y, state) do
    case Map.get(sb.marks, rel_y) do
      %{first_idx: target_idx} ->
        displayed_logs = ViewHelper.get_displayed_logs(state)
        layout = ViewHelper.build_row_layout(state, displayed_logs)
        {row_start, _row_end} = RowLayout.log_to_row_range(layout, target_idx)
        target_scroll = max(0, min(sb.max_scroll, row_start - 2))

        {final_scroll, new_since_pin} =
          if target_scroll >= sb.max_scroll,
            do: {:bottom, 0},
            else: {target_scroll, Map.get(state, :new_logs_since_pin, 0)}

        new_state =
          state
          |> Map.put(:active_panel, :logs)
          |> Map.put(:mode, :browsing)
          |> Map.put(:logs_scroll_y, final_scroll)
          |> Map.put(:new_logs_since_pin, new_since_pin)
          |> Map.put(:scrollbar_dragging, false)
          |> reset_drag_state()

        {new_state, []}

      nil ->
        grab_offset = div(sb.thumb_h, 2)

        target =
          LogsSelection.scrollbar_pos_for_thumb(
            sb.rect.height,
            sb.total_rows,
            rel_y - grab_offset
          )

        {final_scroll, new_since_pin} =
          if target >= sb.max_scroll,
            do: {:bottom, 0},
            else: {target, Map.get(state, :new_logs_since_pin, 0)}

        new_state =
          state
          |> Map.put(:active_panel, :logs)
          |> Map.put(:mode, :browsing)
          |> Map.put(:logs_scroll_y, final_scroll)
          |> Map.put(:new_logs_since_pin, new_since_pin)
          |> Map.put(:scrollbar_dragging, true)
          |> Map.put(:scrollbar_grab_offset, grab_offset)
          |> reset_drag_state()

        {new_state, []}
    end
  end

  defp handle_scrollbar_drag(%ExRatatui.Event.Mouse{y: my}, state, logs_area) do
    sb = resolve_scrollbar_meta(state, logs_area)

    if sb.visible and sb.rect != nil do
      grab_offset = Map.get(state, :scrollbar_grab_offset, 0)
      rel_y = my - sb.rect.y

      target =
        LogsSelection.scrollbar_pos_for_thumb(sb.rect.height, sb.total_rows, rel_y - grab_offset)

      {final_scroll, new_since_pin} =
        if target >= sb.max_scroll,
          do: {:bottom, 0},
          else: {target, Map.get(state, :new_logs_since_pin, 0)}

      {state
       |> Map.put(:logs_scroll_y, final_scroll)
       |> Map.put(:new_logs_since_pin, new_since_pin), []}
    else
      {Map.put(state, :scrollbar_dragging, false), []}
    end
  end

  # ── Char-Level Drag, Double-Click & Triple-Click Selection ───────────

  defp handle_mouse_down(mouse, state, logs_area) do
    state = %{state | active_panel: :logs}
    displayed_logs = ViewHelper.get_displayed_logs(state)

    if displayed_logs != [] do
      max_scroll = get_max_scroll(state, displayed_logs)
      current_scroll = get_current_scroll(state, max_scroll)
      pinned_state = %{state | logs_scroll_y: current_scroll}

      {log_idx, col} =
        screen_xy_to_log_pos(mouse.x, mouse.y, logs_area, pinned_state, displayed_logs)

      pos = {log_idx, col}

      now = System.monotonic_time(:millisecond)
      prev = Map.get(state, :last_click)

      click_count =
        case prev do
          %{time: t, x: px, y: py, count: c}
          when now - t < @double_click_ms and px == mouse.x and py == mouse.y ->
            if c >= 3, do: 1, else: c + 1

          _ ->
            1
        end

      click_info = %{time: now, x: mouse.x, y: mouse.y, count: click_count}

      case click_count do
        2 ->
          # Double-click: smart token select (UUID / IP / URL / path / key=val / word) + auto-copy
          entry = Enum.at(displayed_logs, log_idx)
          text = LogsPane.formatted_line_text(entry)

          case LogsSelection.smart_token_bounds(text, col) do
            {start_col, end_col} ->
              sel_state =
                pinned_state
                |> Map.put(:mode, :selecting)
                |> Map.put(:selection_kind, :char)
                |> Map.put(:visual_anchor, {log_idx, start_col})
                |> Map.put(:visual_cursor, {log_idx, end_col})
                |> Map.put(:last_click, click_info)
                |> reset_drag_state()

              Caudata.UI.Components.LogsPane.EventHandler.copy_selected_logs(
                sel_state,
                displayed_logs
              )

            nil ->
              {pinned_state
               |> Map.put(:mode, :selecting)
               |> Map.put(:selection_kind, :char)
               |> Map.put(:visual_anchor, pos)
               |> Map.put(:visual_cursor, pos)
               |> Map.put(:last_click, click_info)
               |> reset_drag_state(), []}
          end

        3 ->
          # Triple-click: select full raw line + auto-copy
          sel_state =
            pinned_state
            |> Map.put(:mode, :selecting)
            |> Map.put(:selection_kind, :line)
            |> Map.put(:visual_anchor, log_idx)
            |> Map.put(:visual_cursor, log_idx)
            |> Map.put(:last_click, %{click_info | count: 0})
            |> reset_drag_state()

          Caudata.UI.Components.LogsPane.EventHandler.copy_selected_logs(
            sel_state,
            displayed_logs
          )

        _ ->
          new_state =
            pinned_state
            |> Map.put(:mode, :selecting)
            |> Map.put(:selection_kind, :char)
            |> Map.put(:visual_anchor, pos)
            |> Map.put(:visual_cursor, pos)
            |> Map.put(:last_click, click_info)
            |> reset_drag_state()

          {new_state, []}
      end
    else
      {state, []}
    end
  end

  defp handle_mouse_drag(mouse, state, logs_area) do
    inner = ViewHelper.inner_rect(logs_area)
    displayed_logs = ViewHelper.get_displayed_logs(state)

    if displayed_logs != [] do
      logs_height = ViewHelper.get_logs_pane_height(state)
      max_scroll = get_max_scroll(state, displayed_logs)
      current_scroll = get_current_scroll(state, max_scroll)
      prefix_width = if Map.get(state, :show_timestamps, false), do: 22, else: 2

      scroll_x =
        if ViewHelper.logs_wrap?(state), do: 0, else: max(0, Map.get(state, :logs_scroll_x, 0))

      col_at_x = scroll_x + max(0, mouse.x - inner.x - prefix_width)
      layout = ViewHelper.build_row_layout(state, displayed_logs)
      last_log_idx = max(0, length(displayed_logs) - 1)

      pos_at_visual_y = fn visual_y ->
        {idx, _offset} = RowLayout.row_to_log_offset(layout, visual_y)
        clamped_idx = clamp(idx, 0, last_log_idx)

        if Map.get(state, :selection_kind, :line) == :char do
          {clamped_idx, col_at_x}
        else
          clamped_idx
        end
      end

      top_edge = inner.y
      bottom_edge = inner.y + logs_height - 1
      char_mode? = Map.get(state, :selection_kind, :line) == :char

      cond do
        # Dragging past (or at, in :line mode) bottom edge -> auto-scroll DOWN
        (char_mode? and mouse.y > bottom_edge) or (not char_mode? and mouse.y >= bottom_edge) ->
          bottom_pos = pos_at_visual_y.(current_scroll + max(0, logs_height - 1))

          if mouse.y > bottom_edge or same_log_row?(state.visual_cursor, bottom_pos) do
            scroll_delta = clamp(max(1, mouse.y - bottom_edge), 1, 5)

            if current_scroll < max_scroll do
              new_scroll = min(max_scroll, current_scroll + scroll_delta)
              new_cursor = pos_at_visual_y.(new_scroll + max(0, logs_height - 1))
              state = schedule_drag_tick_if_needed(state)

              new_state = %{
                state
                | logs_scroll_y: new_scroll,
                  visual_cursor: new_cursor,
                  mouse_dragging: true,
                  mouse_drag_auto_scroll: {:down, scroll_delta}
              }

              {new_state, []}
            else
              new_state = %{
                state
                | logs_scroll_y: current_scroll,
                  visual_cursor: bottom_pos,
                  mouse_dragging: true,
                  mouse_drag_auto_scroll: nil
              }

              {new_state, []}
            end
          else
            new_state = %{
              state
              | logs_scroll_y: current_scroll,
                visual_cursor: bottom_pos,
                mouse_dragging: true,
                mouse_drag_auto_scroll: nil
            }

            {new_state, []}
          end

        # Dragging past (or at, in :line mode) top edge -> auto-scroll UP
        (char_mode? and mouse.y < top_edge) or (not char_mode? and mouse.y <= top_edge) ->
          top_pos = pos_at_visual_y.(current_scroll)

          if mouse.y < top_edge or same_log_row?(state.visual_cursor, top_pos) do
            scroll_delta = clamp(max(1, top_edge - mouse.y), 1, 5)

            if current_scroll > 0 do
              new_scroll = max(0, current_scroll - scroll_delta)
              new_cursor = pos_at_visual_y.(new_scroll)
              state = schedule_drag_tick_if_needed(state)

              new_state = %{
                state
                | logs_scroll_y: new_scroll,
                  visual_cursor: new_cursor,
                  mouse_dragging: true,
                  mouse_drag_auto_scroll: {:up, scroll_delta}
              }

              if new_scroll == 0 and current_scroll > 0 and state.logs_fetch_limit < 10000 and
                   not state.loading_history do
                new_limit = min(state.logs_fetch_limit + 1000, 10000)

                load_state = %{
                  new_state
                  | logs_fetch_limit: new_limit,
                    loading_history: true,
                    logs_len_before_history_load: length(state.logs)
                }

                {load_state, [{:command, {:load_history, new_limit}}]}
              else
                {new_state, []}
              end
            else
              new_state = %{
                state
                | logs_scroll_y: current_scroll,
                  visual_cursor: top_pos,
                  mouse_dragging: true,
                  mouse_drag_auto_scroll: nil
              }

              if state.logs_fetch_limit < 10000 and not state.loading_history do
                new_limit = min(state.logs_fetch_limit + 1000, 10000)

                load_state = %{
                  new_state
                  | logs_fetch_limit: new_limit,
                    loading_history: true,
                    logs_len_before_history_load: length(state.logs)
                }

                {load_state, [{:command, {:load_history, new_limit}}]}
              else
                {new_state, []}
              end
            end
          else
            new_state = %{
              state
              | logs_scroll_y: current_scroll,
                visual_cursor: top_pos,
                mouse_dragging: true,
                mouse_drag_auto_scroll: nil
            }

            {new_state, []}
          end

        # Dragging strictly inside the visible logs area (uses render-time row_map when valid)
        true ->
          {log_idx, col} =
            screen_xy_to_log_pos(
              mouse.x,
              mouse.y,
              logs_area,
              %{state | logs_scroll_y: current_scroll},
              displayed_logs
            )

          new_cursor =
            if Map.get(state, :selection_kind, :line) == :char,
              do: {log_idx, col},
              else: log_idx

          new_state = %{
            state
            | logs_scroll_y: current_scroll,
              visual_cursor: new_cursor,
              mouse_dragging: true,
              mouse_drag_auto_scroll: nil
          }

          {new_state, []}
      end
    else
      {state, []}
    end
  end

  defp handle_mouse_up(state) do
    sb_dragging? = Map.get(state, :scrollbar_dragging, false)
    dragging? = Map.get(state, :mouse_dragging, false)

    state =
      state
      |> Map.put(:scrollbar_dragging, false)
      |> reset_drag_state()

    has_drag_range? =
      not sb_dragging? and dragging? and state.visual_anchor != nil and
        state.visual_cursor != nil and state.visual_anchor != state.visual_cursor

    if has_drag_range? do
      displayed_logs = ViewHelper.get_displayed_logs(state)
      Caudata.UI.Components.LogsPane.EventHandler.copy_selected_logs(state, displayed_logs)
    else
      {state, []}
    end
  end

  @doc """
  Handles periodic auto-scrolling ticks during mouse drag-selection.
  Drops stale ticks whose `gen` does not match `state.mouse_drag_gen`.
  """
  def handle_drag_tick(state, gen \\ nil) do
    current_gen = Map.get(state, :mouse_drag_gen, 0)

    if gen != nil and gen != current_gen do
      {state, []}
    else
      do_handle_drag_tick(state)
    end
  end

  defp do_handle_drag_tick(state) do
    auto_scroll = Map.get(state, :mouse_drag_auto_scroll)

    if state.mode == :selecting and auto_scroll != nil do
      displayed_logs = ViewHelper.get_displayed_logs(state)

      if displayed_logs != [] do
        logs_height = ViewHelper.get_logs_pane_height(state)
        max_scroll = get_max_scroll(state, displayed_logs)
        last_log_idx = max(0, length(displayed_logs) - 1)
        current_scroll = get_current_scroll(state, max_scroll)
        layout = ViewHelper.build_row_layout(state, displayed_logs)
        char_mode? = Map.get(state, :selection_kind, :line) == :char

        cursor_at_visual_y = fn visual_y ->
          {idx, _offset} = RowLayout.row_to_log_offset(layout, visual_y)
          clamped_idx = clamp(idx, 0, last_log_idx)

          if char_mode? do
            col =
              case state.visual_cursor do
                {_i, c} -> c
                _ -> 0
              end

            {clamped_idx, col}
          else
            clamped_idx
          end
        end

        case auto_scroll do
          {:down, delta} ->
            if current_scroll < max_scroll do
              new_scroll = min(max_scroll, current_scroll + delta)
              new_cursor = cursor_at_visual_y.(new_scroll + max(0, logs_height - 1))
              gen = Map.get(state, :mouse_drag_gen, 0)
              Process.send_after(self(), {:mouse_drag_tick, gen}, 60)
              new_state = %{state | logs_scroll_y: new_scroll, visual_cursor: new_cursor}
              {new_state, []}
            else
              bottom_cursor = cursor_at_visual_y.(current_scroll + max(0, logs_height - 1))
              new_state = %{state | visual_cursor: bottom_cursor, mouse_drag_auto_scroll: nil}
              {new_state, []}
            end

          {:up, delta} ->
            if current_scroll > 0 do
              new_scroll = max(0, current_scroll - delta)
              new_cursor = cursor_at_visual_y.(new_scroll)
              gen = Map.get(state, :mouse_drag_gen, 0)
              Process.send_after(self(), {:mouse_drag_tick, gen}, 60)
              new_state = %{state | logs_scroll_y: new_scroll, visual_cursor: new_cursor}

              if new_scroll == 0 and state.logs_fetch_limit < 10000 and not state.loading_history do
                new_limit = min(state.logs_fetch_limit + 1000, 10000)

                load_state = %{
                  new_state
                  | logs_fetch_limit: new_limit,
                    loading_history: true,
                    logs_len_before_history_load: length(state.logs)
                }

                {load_state, [{:command, {:load_history, new_limit}}]}
              else
                {new_state, []}
              end
            else
              top_cursor = cursor_at_visual_y.(0)
              new_state = %{state | visual_cursor: top_cursor, mouse_drag_auto_scroll: nil}

              if state.logs_fetch_limit < 10000 and not state.loading_history do
                new_limit = min(state.logs_fetch_limit + 1000, 10000)

                load_state = %{
                  new_state
                  | logs_fetch_limit: new_limit,
                    loading_history: true,
                    logs_len_before_history_load: length(state.logs)
                }

                {load_state, [{:command, {:load_history, new_limit}}]}
              else
                {new_state, []}
              end
            end

          _ ->
            {Map.put(state, :mouse_drag_auto_scroll, nil), []}
        end
      else
        {Map.put(state, :mouse_drag_auto_scroll, nil), []}
      end
    else
      {Map.put(state, :mouse_drag_auto_scroll, nil), []}
    end
  end

  defp schedule_drag_tick_if_needed(state) do
    if Map.get(state, :mouse_drag_auto_scroll) == nil do
      next_gen = Map.get(state, :mouse_drag_gen, 0) + 1
      Process.send_after(self(), {:mouse_drag_tick, next_gen}, 60)
      Map.put(state, :mouse_drag_gen, next_gen)
    else
      state
    end
  end

  defp reset_drag_state(state) do
    next_gen = Map.get(state, :mouse_drag_gen, 0) + 1

    state
    |> Map.put(:mouse_dragging, false)
    |> Map.put(:mouse_drag_auto_scroll, nil)
    |> Map.put(:mouse_drag_gen, next_gen)
  end

  defp same_log_row?({i1, _}, {i2, _}), do: i1 == i2
  defp same_log_row?(i1, i2), do: i1 == i2

  # ── Sidebar Mouse Selection & Scrolling ───────────────────────────────

  defp handle_sidebar_scroll(mouse, state, sidebar_area) do
    state =
      %{
        state
        | active_panel: :sidebar,
          mode: :browsing,
          visual_anchor: nil,
          visual_cursor: nil
      }
      |> Map.put(:mouse_dragging, false)
      |> Map.put(:mouse_drag_auto_scroll, nil)

    boxes = Caudata.UI.Components.Sidebar.layout_boxes(sidebar_area)
    box1_area = Enum.at(boxes, 0)
    box2_area = Enum.at(boxes, 1)

    cond do
      box1_area && inside_area?(mouse, box1_area) ->
        scroll_servers(mouse.kind, state)

      box2_area && inside_area?(mouse, box2_area) ->
        scroll_containers(mouse.kind, state)

      true ->
        case Map.get(state, :sidebar_focus, :servers) do
          :servers -> scroll_servers(mouse.kind, state)
          _ -> scroll_containers(mouse.kind, state)
        end
    end
  end

  defp scroll_servers(kind, state) do
    profiles = state.profiles || []
    total = length(profiles)

    if total == 0 do
      {Map.put(state, :sidebar_focus, :servers), []}
    else
      current_idx = Enum.find_index(profiles, &(&1.id == state.selected_profile_id))

      new_idx =
        cond do
          is_nil(current_idx) ->
            0

          kind == "scroll_up" ->
            max(0, current_idx - 1)

          kind == "scroll_down" ->
            min(total - 1, current_idx + 1)
        end

      if not is_nil(current_idx) and new_idx == current_idx do
        {Map.put(state, :sidebar_focus, :servers), []}
      else
        new_profile = Enum.at(profiles, new_idx)
        {new_state, cmds} = Caudata.UI.Components.Sidebar.select_server(new_profile.id, state)
        {Map.put(new_state, :sidebar_focus, :servers), cmds}
      end
    end
  end

  defp scroll_containers(kind, state) do
    containers =
      Caudata.UI.Components.Sidebar.get_enabled_containers_for_profile(
        state,
        state.selected_profile_id
      )

    total = length(containers)

    if total == 0 do
      {Map.put(state, :sidebar_focus, :containers), []}
    else
      current_idx =
        Enum.find_index(
          containers,
          &(to_string(&1.id) == to_string(state.selected_container_id))
        )

      new_idx =
        cond do
          is_nil(current_idx) ->
            0

          kind == "scroll_up" ->
            max(0, current_idx - 1)

          kind == "scroll_down" ->
            min(total - 1, current_idx + 1)
        end

      if not is_nil(current_idx) and new_idx == current_idx do
        {Map.put(state, :sidebar_focus, :containers), []}
      else
        new_container = Enum.at(containers, new_idx)

        {new_state, cmds} =
          Caudata.UI.Components.Sidebar.select_container(
            state.selected_profile_id,
            new_container.id,
            new_container.name,
            state
          )

        {Map.put(new_state, :sidebar_focus, :containers), cmds}
      end
    end
  end

  defp handle_sidebar_click(mouse, state, sidebar_area) do
    state =
      %{
        state
        | active_panel: :sidebar,
          mode: :browsing,
          visual_anchor: nil,
          visual_cursor: nil
      }
      |> Map.put(:mouse_dragging, false)
      |> Map.put(:mouse_drag_auto_scroll, nil)

    boxes = Caudata.UI.Components.Sidebar.layout_boxes(sidebar_area)
    box1_area = Enum.at(boxes, 0)
    box2_area = Enum.at(boxes, 1)

    cond do
      box1_area && inside_area?(mouse, ViewHelper.inner_rect(box1_area)) ->
        inner = ViewHelper.inner_rect(box1_area)
        row = mouse.y - inner.y

        profiles = state.profiles || []
        selected_idx = Enum.find_index(profiles, &(&1.id == state.selected_profile_id))
        scroll_y = ViewHelper.centered_scroll_y(selected_idx, length(profiles), inner.height)
        actual_idx = scroll_y + row

        if actual_idx >= 0 and actual_idx < length(profiles) do
          profile = Enum.at(profiles, actual_idx)
          {new_state, cmds} = Caudata.UI.Components.Sidebar.select_server(profile.id, state)
          {Map.put(new_state, :sidebar_focus, :servers), cmds}
        else
          {Map.put(state, :sidebar_focus, :servers), []}
        end

      box2_area && inside_area?(mouse, ViewHelper.inner_rect(box2_area)) ->
        inner = ViewHelper.inner_rect(box2_area)
        row = mouse.y - inner.y

        containers =
          Caudata.UI.Components.Sidebar.get_enabled_containers_for_profile(
            state,
            state.selected_profile_id
          )

        selected_idx =
          Enum.find_index(
            containers,
            &(to_string(&1.id) == to_string(state.selected_container_id))
          )

        scroll_y = ViewHelper.centered_scroll_y(selected_idx, length(containers), inner.height)
        actual_idx = scroll_y + row

        if actual_idx >= 0 and actual_idx < length(containers) do
          container = Enum.at(containers, actual_idx)

          {new_state, cmds} =
            Caudata.UI.Components.Sidebar.select_container(
              state.selected_profile_id,
              container.id,
              container.name,
              state
            )

          {Map.put(new_state, :sidebar_focus, :containers), cmds}
        else
          {Map.put(state, :sidebar_focus, :containers), []}
        end

      true ->
        {state, []}
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  def get_logs_area(state), do: ViewHelper.logs_area_rect(state)

  def get_sidebar_area(state), do: ViewHelper.sidebar_area_rect(state)

  def inside_area?(%ExRatatui.Event.Mouse{x: x, y: y}, %Rect{x: rx, y: ry, width: rw, height: rh}) do
    x >= rx and x < rx + rw and y >= ry and y < ry + rh
  end

  @doc """
  Maps screen `(x, y)` inside `logs_area` to `{raw_idx, col}`, preferring the
  render-time O(1) `row_map` when fresh and falling back to `RowLayout`.
  """
  def screen_xy_to_log_pos(mouse_x, mouse_y, logs_area, state, displayed_logs) do
    max_idx = max(0, length(displayed_logs) - 1)

    case LogsPane.render_meta_for(state) do
      %{content_rect: %Rect{x: cx, y: cy, height: ch}, prefix_width: pw, row_map: row_map}
      when tuple_size(row_map) > 0 ->
        rel_y = clamp(mouse_y - cy, 0, max(0, min(ch - 1, tuple_size(row_map) - 1)))
        {raw_idx, seg_start_col} = elem(row_map, rel_y)
        col = seg_start_col + max(0, mouse_x - cx - pw)
        {clamp(raw_idx, 0, max_idx), col}

      _ ->
        inner = ViewHelper.inner_rect(logs_area)
        prefix_width = if Map.get(state, :show_timestamps, false), do: 22, else: 2

        scroll_x =
          if ViewHelper.logs_wrap?(state), do: 0, else: max(0, Map.get(state, :logs_scroll_x, 0))

        log_idx = screen_y_to_log_index(mouse_y, inner, state, displayed_logs)
        {log_idx, scroll_x + max(0, mouse_x - inner.x - prefix_width)}
    end
  end

  def screen_y_to_log_index(mouse_y, %Rect{y: ry, height: rh}, state, displayed_logs) do
    max_scroll = get_max_scroll(state, displayed_logs)
    current_scroll = get_current_scroll(state, max_scroll)
    relative_y = clamp(mouse_y - ry, 0, max(0, rh - 1))
    target_visual_y = current_scroll + relative_y

    layout = ViewHelper.build_row_layout(state, displayed_logs)
    {log_index, _offset} = RowLayout.row_to_log_offset(layout, target_visual_y)

    max_idx = max(0, length(displayed_logs) - 1)
    clamp(log_index, 0, max_idx)
  end

  defp get_current_scroll(state, max_scroll) do
    case state.logs_scroll_y do
      :bottom -> max_scroll
      val when is_integer(val) -> val
      _ -> 0
    end
  end

  defp get_max_scroll(state, displayed_logs) do
    ViewHelper.get_max_scroll(state, displayed_logs)
  end

  defp clamp(val, min_val, max_val) do
    val |> max(min_val) |> min(max_val)
  end

  # ── Footer Mouse Action Bar ──────────────────────────────────────────

  defp handle_footer_click(%ExRatatui.Event.Mouse{x: x}, state) do
    shortcuts = Caudata.UI.KeyRegistry.get_shortcuts(state)

    shortcut_hit =
      shortcuts
      |> Enum.reduce_while(0, fn s, col_acc ->
        len = String.length(s.key <> " " <> s.label)
        next_acc = col_acc + len

        if x >= col_acc and x < next_acc do
          {:halt, s}
        else
          {:cont, next_acc}
        end
      end)

    case shortcut_hit do
      %{key: key_str} ->
        key_data = parse_key_from_shortcut(key_str)
        Caudata.UI.KeyHandler.handle_key_event(key_data, state)

      _ ->
        {state, []}
    end
  end

  defp parse_key_from_shortcut(key_str) do
    cond do
      String.contains?(key_str, "Tab") or String.contains?(key_str, "1-3") ->
        %{key: :tab, modifiers: []}

      String.contains?(key_str, "m/Enter") ->
        %{key: :char, char: "m", modifiers: []}

      String.contains?(key_str, "y/Enter") ->
        %{key: :char, char: "y", modifiers: []}

      String.contains?(key_str, "n/Esc") ->
        %{key: :char, char: "n", modifiers: []}

      String.contains?(key_str, "Space") ->
        %{key: :char, char: " ", modifiers: []}

      String.contains?(key_str, "d/") or key_str == "[d]" ->
        %{key: :char, char: "d", modifiers: []}

      String.contains?(key_str, "g/G") ->
        %{key: :char, char: "g", modifiers: []}

      String.contains?(key_str, "o") ->
        %{key: :char, char: "o", modifiers: []}

      String.contains?(key_str, "e/E") ->
        %{key: :char, char: "e", modifiers: []}

      key_str == "[r]" ->
        %{key: :char, char: "r", modifiers: []}

      String.contains?(key_str, "a") ->
        %{key: :char, char: "a", modifiers: []}

      String.contains?(key_str, "s") and not String.contains?(key_str, "Esc") ->
        %{key: :char, char: "s", modifiers: []}

      String.contains?(key_str, "f") ->
        %{key: :char, char: "f", modifiers: []}

      String.contains?(key_str, "?") ->
        %{key: :char, char: "?", modifiers: []}

      String.contains?(key_str, "/") ->
        %{key: :char, char: "/", modifiers: []}

      String.contains?(key_str, "t") ->
        %{key: :char, char: "t", modifiers: []}

      String.contains?(key_str, "w") ->
        %{key: :char, char: "w", modifiers: []}

      String.contains?(key_str, "v") ->
        %{key: :char, char: "v", modifiers: []}

      String.contains?(key_str, "y") ->
        %{key: :char, char: "y", modifiers: []}

      String.contains?(key_str, "q") ->
        %{key: :char, char: "q", modifiers: []}

      String.contains?(key_str, "Esc") ->
        %{key: :escape, modifiers: []}

      String.contains?(key_str, "Enter") ->
        %{key: :enter, modifiers: []}

      true ->
        %{key: :char, char: "", modifiers: []}
    end
  end

  # ── Modal Mouse Handling ──────────────────────────────────────────────

  defp handle_modal_scroll(direction, _context, state) do
    modal_type = Map.get(state, :modal_type)

    cond do
      modal_type == :select_ssh ->
        options_count = length(Map.get(state, :ssh_config_profiles, [])) + 2
        current_index = Map.get(state, :modal_selected_index, 0)

        new_index =
          Caudata.UI.ViewHelper.navigate_bounded_index(current_index, direction, options_count)

        {Map.put(state, :modal_selected_index, new_index), []}

      modal_type == :settings ->
        case Map.get(state, :settings_focus, :servers) do
          :servers ->
            profiles = Map.get(state, :profiles, [])
            current = Map.get(state, :settings_selected_profile_idx, 0)

            new_idx =
              Caudata.UI.ViewHelper.navigate_bounded_index(current, direction, length(profiles))

            profile = Enum.at(profiles, new_idx)
            connection_fields = ViewHelper.connection_fields_for_profile(profile)

            {Map.merge(state, %{
               settings_selected_profile_idx: new_idx,
               settings_connection_fields: connection_fields
             }), []}

          :containers ->
            profile =
              Enum.find(
                Map.get(state, :profiles, []),
                &(&1.id == Map.get(state, :selected_profile_id))
              )

            containers = if profile, do: Map.get(state.containers, profile.id, []), else: []
            docker_only = Caudata.UI.ViewHelper.filter_docker_containers(containers)
            current = Map.get(state, :settings_container_idx, 0)

            new_idx =
              Caudata.UI.ViewHelper.navigate_bounded_index(
                current,
                direction,
                length(docker_only)
              )

            {Map.put(state, :settings_container_idx, new_idx), []}

          :services ->
            profile =
              Enum.find(
                Map.get(state, :profiles, []),
                &(&1.id == Map.get(state, :selected_profile_id))
              )

            containers = if profile, do: Map.get(state.containers, profile.id, []), else: []
            services_only = Caudata.UI.ViewHelper.filter_system_services(containers)

            filtered =
              Caudata.UI.Components.SettingsModal.ServicesTab.filter_services(
                services_only,
                Map.get(state, :settings_service_search, "")
              )

            current = Map.get(state, :settings_service_idx, 0)

            new_idx =
              Caudata.UI.ViewHelper.navigate_bounded_index(current, direction, length(filtered))

            {Map.put(state, :settings_service_idx, new_idx), []}

          :custom_logs ->
            profile =
              Enum.find(
                Map.get(state, :profiles, []),
                &(&1.id == Map.get(state, :selected_profile_id))
              )

            custom_logs = if profile, do: Map.get(profile, :custom_logs) || [], else: []
            current = Map.get(state, :settings_custom_log_idx, 0)

            new_idx =
              Caudata.UI.ViewHelper.navigate_bounded_index(
                current,
                direction,
                length(custom_logs)
              )

            {Map.put(state, :settings_custom_log_idx, new_idx), []}

          _ ->
            {state, []}
        end

      modal_type == :level_filter ->
        current = Map.get(state, :level_filter_modal_selected_index, 0)
        new_idx = Caudata.UI.ViewHelper.navigate_bounded_index(current, direction, 4)
        {Map.put(state, :level_filter_modal_selected_index, new_idx), []}

      modal_type == :container_action ->
        actions = Caudata.UI.Components.ContainerActionModal.get_available_actions(state)
        current = Map.get(state, :container_action_modal_selected_index, 0)

        new_idx =
          Caudata.UI.ViewHelper.navigate_bounded_index(current, direction, length(actions))

        {Map.put(state, :container_action_modal_selected_index, new_idx), []}

      modal_type == :container_inspect ->
        inspect_raw = Map.get(state, :container_inspect_data, "")
        mode = Map.get(state, :container_inspect_mode, :summary)

        selected_profile =
          Enum.find(
            Map.get(state, :profiles, []),
            &(&1.id == Map.get(state, :selected_profile_id))
          )

        server_host = (selected_profile && selected_profile.host_name) || ""

        {_formatted_lines, total_lines, _is_running} =
          Caudata.UI.Components.ContainerInspectModal.get_inspect_info(
            inspect_raw,
            mode,
            server_host
          )

        inner_height = max(1, div(Map.get(state, :height, 24) * 80, 100) - 4)
        max_scroll = max(0, total_lines - inner_height)
        scroll_y = Map.get(state, :container_inspect_scroll_y, 0)

        new_scroll =
          if direction == "scroll_up",
            do: max(0, scroll_y - 1),
            else: min(max_scroll, scroll_y + 1)

        {Map.put(state, :container_inspect_scroll_y, new_scroll), []}

      modal_type == :log_detail ->
        entry = Map.get(state, :log_detail_entry) || %{message: ""}
        width = Map.get(state, :width, 80)
        height = Map.get(state, :height, 24)
        inner_width = max(20, div(width * 85, 100) - 4)
        inner_height = max(1, div(height * 80, 100) - 4)
        {body_lines, _label} = LogsPane.build_detail_lines(entry, inner_width)
        max_scroll = max(0, length(body_lines) - inner_height)
        scroll_y = max(0, Map.get(state, :log_detail_scroll_y, 0))

        new_scroll =
          if direction == "scroll_up",
            do: max(0, scroll_y - 1),
            else: min(max_scroll, scroll_y + 1)

        {Map.put(state, :log_detail_scroll_y, new_scroll), []}

      modal_type == :help ->
        inner_height = max(1, div(Map.get(state, :height, 24) * 80, 100) - 4)
        max_scroll = max(0, Caudata.UI.Components.HelpModal.total_lines() - inner_height)
        scroll_y = Map.get(state, :help_modal_scroll_y, 0)

        new_scroll =
          if direction == "scroll_up",
            do: max(0, scroll_y - 1),
            else: min(max_scroll, scroll_y + 1)

        {Map.put(state, :help_modal_scroll_y, new_scroll), []}

      true ->
        {state, []}
    end
  end

  defp handle_modal_click(context, mouse, state) do
    w = Map.get(state, :width, 80)
    h = Map.get(state, :height, 24)

    cond do
      context in [:settings, :settings_input, :settings_service_search, :settings_tab] or
          Map.get(state, :modal_type) == :settings ->
        modal_rect = modal_centered_rect(w, h, 80, 90, 40, 12)

        if inside_area?(mouse, modal_rect) do
          inner = ViewHelper.inner_rect(modal_rect)
          rel_y = mouse.y - inner.y
          rel_x = mouse.x - inner.x

          cond do
            # Line 2 is tabs line
            rel_y == 2 ->
              tabs = [
                {:servers, " [ Servers ] "},
                {:connection, " [ SSH Connection ] "},
                {:containers, " [ Docker Containers ] "},
                {:services, " [ System Services ] "},
                {:custom_logs, " [ Custom Logs ] "}
              ]

              hit_tab =
                tabs
                |> Enum.reduce_while(0, fn {focus, name}, col_acc ->
                  len = String.length(name) + 1
                  next_acc = col_acc + len

                  if rel_x >= col_acc and rel_x < next_acc do
                    {:halt, focus}
                  else
                    {:cont, next_acc}
                  end
                end)

              case hit_tab do
                atom when is_atom(atom) ->
                  {Map.put(state, :settings_focus, atom), []}

                _ ->
                  {state, []}
              end

            # Tab content rows (rel_y >= 4)
            rel_y >= 4 ->
              display_rows_limit = max(3, modal_rect.height - 11)
              clicked_row = rel_y - 4

              case state.settings_focus do
                :servers ->
                  total = length(Map.get(state, :profiles, []))

                  selected_idx =
                    min(
                      max(0, Map.get(state, :settings_selected_profile_idx, 0)),
                      max(0, total - 1)
                    )

                  start_row = ViewHelper.scroll_start_row(selected_idx, display_rows_limit)
                  target_idx = start_row + clicked_row

                  if clicked_row >= 0 and clicked_row < display_rows_limit and target_idx < total do
                    profile = Enum.at(state.profiles, target_idx)
                    connection_fields = ViewHelper.connection_fields_for_profile(profile)

                    {Map.merge(state, %{
                       settings_selected_profile_idx: target_idx,
                       settings_connection_fields: connection_fields
                     }), []}
                  else
                    {state, []}
                  end

                :containers ->
                  profile =
                    Enum.find(
                      Map.get(state, :profiles, []),
                      &(&1.id == Map.get(state, :selected_profile_id))
                    )

                  containers = if profile, do: Map.get(state.containers, profile.id, []), else: []
                  docker_only = ViewHelper.filter_docker_containers(containers)
                  total = length(docker_only)

                  selected_idx =
                    min(max(0, Map.get(state, :settings_container_idx, 0)), max(0, total - 1))

                  start_row = ViewHelper.scroll_start_row(selected_idx, display_rows_limit)
                  target_idx = start_row + clicked_row

                  if clicked_row >= 0 and clicked_row < display_rows_limit and target_idx < total do
                    {Map.put(state, :settings_container_idx, target_idx), []}
                  else
                    {state, []}
                  end

                :services ->
                  profile =
                    Enum.find(
                      Map.get(state, :profiles, []),
                      &(&1.id == Map.get(state, :selected_profile_id))
                    )

                  containers = if profile, do: Map.get(state.containers, profile.id, []), else: []
                  services_only = ViewHelper.filter_system_services(containers)

                  filtered =
                    Caudata.UI.Components.SettingsModal.ServicesTab.filter_services(
                      services_only,
                      Map.get(state, :settings_service_search, "")
                    )

                  total = length(filtered)

                  selected_idx =
                    min(max(0, Map.get(state, :settings_service_idx, 0)), max(0, total - 1))

                  start_row = ViewHelper.scroll_start_row(selected_idx, display_rows_limit)
                  target_idx = start_row + clicked_row

                  if clicked_row >= 0 and clicked_row < display_rows_limit and target_idx < total do
                    {Map.put(state, :settings_service_idx, target_idx), []}
                  else
                    {state, []}
                  end

                :custom_logs ->
                  profile =
                    Enum.find(
                      Map.get(state, :profiles, []),
                      &(&1.id == Map.get(state, :selected_profile_id))
                    )

                  custom_logs = if profile, do: Map.get(profile, :custom_logs) || [], else: []
                  total = length(custom_logs)

                  selected_idx =
                    min(max(0, Map.get(state, :settings_custom_log_idx, 0)), max(0, total - 1))

                  start_row = ViewHelper.scroll_start_row(selected_idx, display_rows_limit)
                  target_idx = start_row + clicked_row

                  if clicked_row >= 0 and clicked_row < display_rows_limit and target_idx < total do
                    {Map.put(state, :settings_custom_log_idx, target_idx), []}
                  else
                    {state, []}
                  end

                _ ->
                  {state, []}
              end

            true ->
              {state, []}
          end
        else
          # Clicked outside modal window -> Close modal
          key_data = %{key: :escape, modifiers: []}
          Caudata.UI.KeyHandler.handle_key_event(key_data, state)
        end

      context == :level_filter or Map.get(state, :modal_type) == :level_filter ->
        modal_rect = modal_centered_rect(w, h, 58, 40, 30, 8)

        if inside_area?(mouse, modal_rect) do
          inner = ViewHelper.inner_rect(modal_rect)
          row = mouse.y - inner.y
          # Header is 2 rows (0, 1). Option items start at row 2
          opt_idx = row - 2

          if opt_idx in 0..3 do
            chosen_level = Caudata.UI.Components.LevelFilterModal.get_level_by_index(opt_idx)
            Caudata.UI.KeyRegistry.apply_level_filter(chosen_level, state)
          else
            {state, []}
          end
        else
          dismiss_modal(state)
        end

      context == :container_action or Map.get(state, :modal_type) == :container_action ->
        modal_rect = modal_centered_rect(w, h, 55, 35, 30, 8)

        if inside_area?(mouse, modal_rect) do
          inner = ViewHelper.inner_rect(modal_rect)
          row = mouse.y - inner.y

          actions = Caudata.UI.Components.ContainerActionModal.get_available_actions(state)

          # Action options start at row 2
          action_idx = row - 2

          if action_idx >= 0 and action_idx < length(actions) do
            Caudata.UI.Components.ContainerActionModal.execute_action(action_idx, actions, state)
          else
            {state, []}
          end
        else
          dismiss_modal(state)
        end

      context in [:select_ssh, :add_server] or Map.get(state, :modal_type) == :select_ssh ->
        modal_rect = modal_centered_rect(w, h, 70, 60, 40, 10)

        if inside_area?(mouse, modal_rect) do
          inner = ViewHelper.inner_rect(modal_rect)
          rel_y = mouse.y - inner.y

          # Header is 2 rows (title + separator). Options start at rel_y == 2
          clicked_row = rel_y - 2

          options = [
            {"+ Manual SSH Connection", :manual},
            {"+ Local Machine Connection", :local}
            | Enum.map(Map.get(state, :ssh_config_profiles, []), &{&1.id, &1})
          ]

          total_options = length(options)
          error_rows = if Map.get(state, :modal_error), do: 2, else: 0
          inner_height = max(3, modal_rect.height - 2)
          display_rows_limit = max(3, inner_height - 2 - error_rows)

          selected_idx =
            min(max(0, Map.get(state, :modal_selected_index, 0)), max(0, total_options - 1))

          start_row = ViewHelper.scroll_start_row(selected_idx, display_rows_limit)
          target_idx = start_row + clicked_row

          if clicked_row >= 0 and clicked_row < display_rows_limit and target_idx < total_options do
            {Map.put(state, :modal_selected_index, target_idx), []}
          else
            {state, []}
          end
        else
          dismiss_modal(state)
        end

      context == :log_detail or Map.get(state, :modal_type) == :log_detail ->
        modal_rect = modal_centered_rect(w, h, 85, 80, 20, 4)

        if not inside_area?(mouse, modal_rect) do
          dismiss_modal(state)
        else
          {state, []}
        end

      true ->
        handle_modal_backdrop_click(mouse, state)
    end
  end

  defp handle_modal_backdrop_click(mouse, state) do
    w = Map.get(state, :width, 80)
    h = Map.get(state, :height, 24)
    modal_rect = modal_centered_rect(w, h, 70, 70, 40, 12)

    if not inside_area?(mouse, modal_rect) do
      dismiss_modal(state)
    else
      {state, []}
    end
  end

  defp modal_centered_rect(w, h, pct_w, pct_h, min_w, min_h) do
    modal_w = clamp(div(w * pct_w, 100), min_w, w)
    modal_h = clamp(div(h * pct_h, 100), min_h, h)
    modal_x = div(w - modal_w, 2)
    modal_y = div(h - modal_h, 2)
    %Rect{x: modal_x, y: modal_y, width: modal_w, height: modal_h}
  end

  defp dismiss_modal(state) do
    key_data = %{key: :escape, modifiers: []}
    Caudata.UI.KeyHandler.handle_key_event(key_data, state)
  end
end
