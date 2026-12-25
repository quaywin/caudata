defmodule Caudata.UI.Components.LogsPane.EventHandler do
  @moduledoc """
  Handles keyboard events and state transitions for the LogsPane component.
  """
  alias Caudata.UI.Components.LogsPane
  alias Caudata.UI.LogsSelection
  alias Caudata.UI.RowLayout
  alias Caudata.UI.ViewHelper

  @doc """
  Handles keys for scrolling logs, regex character typing, visual selection, and clipboard copy.
  """
  def handle_key(key, key_data, model) do
    case model.mode do
      :searching ->
        handle_search_key(key, key_data, model)

      :selecting ->
        handle_visual_mode_key(key, key_data, model)

      _ ->
        handle_normal_mode_key(key, key_data, model)
    end
  end

  # ── Visual Select Mode ──────────────────────────────────────────────

  defp handle_visual_mode_key(key, key_data, model) do
    norm_key = if key == :char, do: Map.get(key_data, :char), else: key
    displayed_logs = ViewHelper.get_displayed_logs(model)
    layout = ViewHelper.build_row_layout(model, displayed_logs)
    last_idx = max(0, layout.count - 1)
    cursor_idx = move_visual_line_cursor(model.visual_cursor)

    anchor_idx =
      if is_tuple(model.visual_anchor),
        do: elem(model.visual_anchor, 0),
        else: model.visual_anchor

    case norm_key do
      # j/k or ↑/↓: move cursor line-by-line (extends selection if anchor != nil)
      k when k in ["j", :down] ->
        new_cursor = min(cursor_idx + 1, last_idx)

        new_model =
          %{
            model
            | visual_cursor: new_cursor,
              visual_anchor: anchor_idx
          }
          |> Map.put(:selection_kind, :line)

        {auto_scroll_to_cursor(new_model, displayed_logs), []}

      k when k in ["k", :up] ->
        line_model =
          model
          |> Map.put(:selection_kind, :line)
          |> Map.put(:visual_cursor, cursor_idx)

        move_cursor_up(line_model, displayed_logs, anchor_idx)

      # v or Space: toggle selection anchor (Start / Stop selection at current cursor)
      k when k in ["v", " ", :space] ->
        if anchor_idx == nil do
          {model
           |> Map.put(:selection_kind, :line)
           |> Map.put(:visual_cursor, cursor_idx)
           |> Map.put(:visual_anchor, cursor_idx), []}
        else
          {model
           |> Map.put(:selection_kind, :line)
           |> Map.put(:visual_cursor, cursor_idx)
           |> Map.put(:visual_anchor, nil), []}
        end

      k when k in ["y", "Y"] ->
        copy_selected_logs(model, displayed_logs)

      :enter ->
        open_log_detail(model)

      "o" ->
        # Swap anchor and cursor (Vim standard visual mode toggle end)
        if anchor_idx != nil do
          new_model =
            %{
              model
              | visual_cursor: anchor_idx,
                visual_anchor: cursor_idx
            }
            |> Map.put(:selection_kind, :line)

          {auto_scroll_to_cursor(new_model, displayed_logs), []}
        else
          {model, []}
        end

      _ ->
        {model, []}
    end
  end

  def copy_selected_logs(model, displayed_logs) do
    cond do
      Map.get(model, :selection_kind, :line) == :char ->
        case ViewHelper.get_char_selection_bounds(model) do
          nil ->
            {model, []}

          {start_pos, end_pos} ->
            text =
              LogsSelection.extract_char_text(
                displayed_logs,
                start_pos,
                end_pos,
                &LogsPane.formatted_line_text/1
              )

            if text == "" do
              {model, []}
            else
              {lo_idx, _} = start_pos
              {hi_idx, _} = end_pos
              copy_selection_text(text, hi_idx - lo_idx + 1, :char, model)
            end
        end

      true ->
        case ViewHelper.get_selection_range(model) do
          nil ->
            case Enum.at(displayed_logs, model.visual_cursor) do
              nil ->
                {model, []}

              entry ->
                text = extract_log_text(entry)
                copy_text_to_clipboard(text, 1, model)
            end

          range ->
            selected_logs = Enum.slice(displayed_logs, range)
            text = selected_logs |> Enum.map(&extract_log_text/1) |> Enum.join("\n")
            copy_text_to_clipboard(text, Enum.count(range), model)
        end
    end
  end

  defp copy_selection_text(text, line_count, :char, model) do
    notification_msg =
      case ViewHelper.copy_to_clipboard(text) do
        :ok ->
          if line_count > 1 do
            "Copied #{line_count} selected lines to clipboard!"
          else
            "Copied #{String.length(text)} chars to clipboard!"
          end

        {:error, _reason} ->
          "Failed to copy to clipboard"
      end

    {%{model | notification: {notification_msg, 25}}, []}
  end

  defp move_cursor_up(model, displayed_logs, anchor) do
    new_cursor = max(model.visual_cursor - 1, 0)
    new_model = %{model | visual_cursor: new_cursor, visual_anchor: anchor}
    scrolled = auto_scroll_to_cursor(new_model, displayed_logs)

    if new_cursor == 0 do
      max_scroll = get_max_scroll(model, displayed_logs)

      current_scroll =
        case model.logs_scroll_y do
          :bottom -> max_scroll
          val -> val
        end

      maybe_trigger_history_fetch(model, scrolled, current_scroll, max_scroll, fn ->
        {scrolled, []}
      end)
    else
      {scrolled, []}
    end
  end

  defp copy_text_to_clipboard(text, count, model) do
    notification_msg =
      case ViewHelper.copy_to_clipboard(text) do
        :ok -> "Copied #{count} log line#{if count > 1, do: "s", else: ""} to clipboard!"
        {:error, _reason} -> "Failed to copy to clipboard"
      end

    {%{
       model
       | notification: {notification_msg, 25}
     }, []}
  end

  defp extract_log_text(%{message: line}), do: line
  defp extract_log_text(line) when is_binary(line), do: line
  defp extract_log_text(other), do: to_string(other)

  defp auto_scroll_to_cursor(model, displayed_logs) do
    logs_height = ViewHelper.get_logs_pane_height(model)
    layout = ViewHelper.build_row_layout(model, displayed_logs)

    raw_cursor =
      case model.visual_cursor do
        {idx, _col} when is_integer(idx) -> idx
        idx when is_integer(idx) -> idx
        _ -> 0
      end

    cursor_idx = max(0, min(raw_cursor, max(0, layout.count - 1)))
    {cursor_wrapped_start, cursor_wrapped_end} = RowLayout.log_to_row_range(layout, cursor_idx)
    max_scroll = max(0, RowLayout.total_rows(layout) - logs_height)

    current_scroll =
      case model.logs_scroll_y do
        :bottom -> max_scroll
        val -> val
      end

    new_scroll =
      cond do
        cursor_wrapped_start < current_scroll ->
          cursor_wrapped_start

        cursor_wrapped_end >= current_scroll + logs_height ->
          max(0, cursor_wrapped_end - logs_height + 1)

        true ->
          current_scroll
      end

    new_scroll = min(new_scroll, max_scroll)
    %{model | logs_scroll_y: new_scroll}
  end

  # ── Normal / Browsing Mode ──────────────────────────────────────────

  defp handle_normal_mode_key(key, key_data, model) do
    norm_key = if key == :char, do: Map.get(key_data, :char), else: key

    consecutive = Map.get(model, :consecutive_key_count, 0)

    scroll_step =
      cond do
        consecutive > 15 -> 15
        consecutive > 5 -> 6
        true -> 3
      end

    case norm_key do
      k when k in ["j", :down] ->
        if model.logs_scroll_y == :bottom do
          {model, []}
        else
          displayed_logs = ViewHelper.get_displayed_logs(model)
          max_scroll = get_max_scroll(model, displayed_logs)

          new_scroll = model.logs_scroll_y + scroll_step

          if new_scroll >= max_scroll do
            {model |> Map.put(:logs_scroll_y, :bottom) |> Map.put(:new_logs_since_pin, 0), []}
          else
            {%{model | logs_scroll_y: new_scroll}, []}
          end
        end

      k when k in ["k", :up] ->
        if model.selected_profile_id do
          displayed_logs = ViewHelper.get_displayed_logs(model)
          max_scroll = get_max_scroll(model, displayed_logs)

          effective_scroll =
            case model.logs_scroll_y do
              :bottom -> max_scroll
              val when is_integer(val) -> min(val, max_scroll)
            end

          maybe_trigger_history_fetch(
            model,
            %{model | logs_scroll_y: effective_scroll},
            effective_scroll,
            max_scroll,
            fn ->
              new_scroll = max(0, effective_scroll - scroll_step)

              final_scroll =
                if model.logs_scroll_y == :bottom and new_scroll == max_scroll,
                  do: :bottom,
                  else: new_scroll

              {%{model | logs_scroll_y: final_scroll}, []}
            end
          )
        else
          {model, []}
        end

      "g" ->
        # Go to top of logs
        fetch_limit = Map.get(model, :logs_fetch_limit, 1000)
        loading? = Map.get(model, :loading_history, false)

        if not is_nil(model.selected_profile_id) and fetch_limit < 10000 and not loading? do
          load_model =
            model
            |> Map.put(:logs_scroll_y, 0)
            |> Map.put(:logs_fetch_limit, 10000)
            |> Map.put(:loading_history, true)
            |> Map.put(:logs_len_before_history_load, length(Map.get(model, :logs, [])))

          {load_model, [{:command, {:load_history, 10000, 0}}]}
        else
          {%{model | logs_scroll_y: 0}, []}
        end

      "G" ->
        # Go to bottom of logs and resume live follow
        {model |> Map.put(:logs_scroll_y, :bottom) |> Map.put(:new_logs_since_pin, 0), []}

      k when k in [:page_up, :pageup] ->
        if model.selected_profile_id do
          displayed_logs = ViewHelper.get_displayed_logs(model)
          logs_height = ViewHelper.get_logs_pane_height(model)
          max_scroll = get_max_scroll(model, displayed_logs)

          effective_scroll =
            case model.logs_scroll_y do
              :bottom -> max_scroll
              val when is_integer(val) -> min(val, max_scroll)
            end

          maybe_trigger_history_fetch(
            model,
            %{model | logs_scroll_y: effective_scroll},
            effective_scroll,
            max_scroll,
            fn ->
              new_scroll = max(0, effective_scroll - logs_height)
              {%{model | logs_scroll_y: new_scroll}, []}
            end
          )
        else
          {model, []}
        end

      k when k in [:page_down, :pagedown] ->
        if model.logs_scroll_y == :bottom do
          {model, []}
        else
          displayed_logs = ViewHelper.get_displayed_logs(model)
          logs_height = ViewHelper.get_logs_pane_height(model)
          max_scroll = get_max_scroll(model, displayed_logs)

          new_scroll = model.logs_scroll_y + logs_height

          if new_scroll >= max_scroll do
            {model |> Map.put(:logs_scroll_y, :bottom) |> Map.put(:new_logs_since_pin, 0), []}
          else
            {%{model | logs_scroll_y: new_scroll}, []}
          end
        end

      "/" ->
        {model |> Map.put(:mode, :searching) |> Map.put(:active_field, :filter_regex), []}

      "v" ->
        displayed_logs = ViewHelper.get_displayed_logs(model)

        if has_real_logs?(model, displayed_logs) do
          last_idx = max(0, length(displayed_logs) - 1)
          inner_width = ViewHelper.get_logs_inner_width(model)
          max_scroll = get_max_scroll(model, displayed_logs)

          cursor_idx =
            case model.logs_scroll_y do
              :bottom ->
                last_idx

              val when is_integer(val) ->
                scroll_y = min(val, max_scroll)
                get_raw_index_at_scroll(displayed_logs, scroll_y, inner_width)
            end

          new_model =
            %{
              model
              | mode: :selecting,
                selection_kind: :line,
                visual_anchor: nil,
                visual_cursor: cursor_idx
            }
            |> auto_scroll_to_cursor(displayed_logs)

          {new_model, []}
        else
          {Map.put(model, :notification, {"No logs to select", 25}), []}
        end

      "y" ->
        copy_all_logs(model)

      "e" ->
        jump_to_error(model, :next)

      "E" ->
        jump_to_error(model, :prev)

      "n" ->
        jump_to_match(model, :next)

      "N" ->
        jump_to_match(model, :prev)

      :enter ->
        open_log_detail(model)

      _ ->
        {model, []}
    end
  end

  defp jump_to_error(model, dir) do
    displayed_logs = ViewHelper.get_displayed_logs(model)

    if not has_real_logs?(model, displayed_logs) do
      {Map.put(model, :notification, {"No logs to scan", 25}), []}
    else
      error_indices =
        displayed_logs
        |> Enum.with_index()
        |> Enum.reduce([], fn {entry, idx}, acc ->
          {is_err, sev} = LogsPane.fast_entry_severity(entry)
          if is_err or sev >= 4, do: [idx | acc], else: acc
        end)
        |> Enum.reverse()

      case error_indices do
        [] ->
          {Map.put(model, :notification, {"No error lines found", 25}), []}

        list ->
          jump_to_indexed_line(model, displayed_logs, list, dir, "Error")
      end
    end
  end

  defp jump_to_match(model, dir) do
    if ViewHelper.active_search_matcher(model) == nil do
      {Map.put(model, :notification, {"No active filter (/ to search)", 25}), []}
    else
      displayed_logs = ViewHelper.get_displayed_logs(model)

      if not has_real_logs?(model, displayed_logs) do
        {Map.put(model, :notification, {"No matching lines", 25}), []}
      else
        layout = ViewHelper.build_row_layout(model, displayed_logs)
        indices = Enum.to_list(0..max(0, layout.count - 1))
        jump_to_indexed_line(model, displayed_logs, indices, dir, "Match")
      end
    end
  end

  defp jump_to_indexed_line(model, displayed_logs, indices, dir, label) do
    layout = ViewHelper.build_row_layout(model, displayed_logs)
    logs_height = ViewHelper.get_logs_pane_height(model)
    max_scroll = max(0, RowLayout.total_rows(layout) - logs_height)

    current_scroll =
      case model.logs_scroll_y do
        :bottom -> max_scroll
        val when is_integer(val) -> val |> max(0) |> min(max_scroll)
      end

    jump_scope = {
      label,
      Map.get(model, :selected_container_id),
      Map.get(model, :logs_stream_gen),
      Map.get(model, :filter_regex, ""),
      Map.get(model, :log_level_filter, :all),
      layout.count
    }

    current_idx =
      case Map.get(model, :logs_jump_state) do
        {^jump_scope, last_scroll, last_idx} when last_scroll == model.logs_scroll_y ->
          last_idx

        _ ->
          {idx, _off} = RowLayout.row_to_log_offset(layout, current_scroll)
          idx
      end

    total = length(indices)

    {target_idx, pos_1based} =
      case dir do
        :next ->
          case Enum.with_index(indices, 1)
               |> Enum.find(fn {idx, _pos} -> idx > current_idx end) do
            {idx, pos} -> {idx, pos}
            nil -> {hd(indices), 1}
          end

        :prev ->
          case indices
               |> Enum.with_index(1)
               |> Enum.reverse()
               |> Enum.find(fn {idx, _pos} -> idx < current_idx end) do
            {idx, pos} -> {idx, pos}
            nil -> {List.last(indices), total}
          end
      end

    {row_start, _row_end} = RowLayout.log_to_row_range(layout, target_idx)
    target_scroll = row_start |> Kernel.-(1) |> max(0) |> min(max_scroll)

    {final_scroll, new_since_pin} =
      if target_scroll >= max_scroll and max_scroll == 0 do
        {:bottom, 0}
      else
        {target_scroll, Map.get(model, :new_logs_since_pin, 0)}
      end

    {model
     |> Map.put(:logs_scroll_y, final_scroll)
     |> Map.put(:logs_jump_state, {jump_scope, final_scroll, target_idx})
     |> Map.put(:new_logs_since_pin, new_since_pin)
     |> Map.put(:notification, {"#{label} #{pos_1based}/#{total} (line #{target_idx + 1})", 25}),
     []}
  end

  defp open_log_detail(model) do
    displayed_logs = ViewHelper.get_displayed_logs(model)

    if not has_real_logs?(model, displayed_logs) do
      {Map.put(model, :notification, {"No log entry to inspect", 25}), []}
    else
      layout = ViewHelper.build_row_layout(model, displayed_logs)
      logs_height = ViewHelper.get_logs_pane_height(model)
      max_scroll = max(0, RowLayout.total_rows(layout) - logs_height)

      target_idx =
        cond do
          model.mode == :selecting and is_integer(model.visual_cursor) ->
            model.visual_cursor

          model.mode == :selecting and is_tuple(model.visual_cursor) ->
            elem(model.visual_cursor, 0)

          model.logs_scroll_y == :bottom ->
            max(0, layout.count - 1)

          is_integer(model.logs_scroll_y) ->
            cur = model.logs_scroll_y |> max(0) |> min(max_scroll)
            {idx, _off} = RowLayout.row_to_log_offset(layout, cur)
            idx

          true ->
            max(0, layout.count - 1)
        end

      entry = Enum.at(displayed_logs, target_idx)

      if entry do
        {model
         |> Map.put(:modal_visible, true)
         |> Map.put(:modal_type, :log_detail)
         |> Map.put(:log_detail_entry, entry)
         |> Map.put(:log_detail_scroll_y, 0), []}
      else
        {model, []}
      end
    end
  end

  defp copy_all_logs(model) do
    displayed_logs = ViewHelper.get_displayed_logs(model)

    if has_real_logs?(model, displayed_logs) do
      text = displayed_logs |> Enum.map(&extract_log_text/1) |> Enum.join("\n")
      count = length(displayed_logs)
      copy_text_to_clipboard(text, count, model)
    else
      {Map.put(model, :notification, {"No logs to copy", 25}), []}
    end
  end

  defp has_real_logs?(model, displayed_logs) do
    model.selected_container_id != nil and
      model.logs != [] and
      not match?(
        [%{timestamp: nil, stream: :stdout, message: msg}]
        when msg in [
               "No logs captured yet.",
               "No container selected. Select a container in the sidebar to view logs."
             ],
        displayed_logs
      )
  end

  # ── Search Mode ─────────────────────────────────────────────────────

  defp handle_search_key(key, key_data, model) do
    case key do
      :paste ->
        text = Map.get(key_data, :content, "")
        update_filter_regex(model, model.filter_regex <> text)

      :backspace ->
        new_val = String.slice(model.filter_regex, 0..-2//1)
        update_filter_regex(model, new_val)

      :enter ->
        {%{model | mode: :browsing, active_field: nil}, []}

      :char ->
        char = Map.get(key_data, :char, "")

        if is_binary(char) and char != "" do
          update_filter_regex(model, model.filter_regex <> char)
        else
          {model, []}
        end

      ch when is_binary(ch) and byte_size(ch) == 1 ->
        update_filter_regex(model, model.filter_regex <> ch)

      _ ->
        {model, []}
    end
  end

  defp update_filter_regex(model, new_val) do
    {error, _compiled} = ViewHelper.compile_filter_regex(new_val)
    {%{model | filter_regex: new_val, filter_error: error}, []}
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp get_max_scroll(model, displayed_logs) do
    ViewHelper.get_max_scroll(model, displayed_logs)
  end

  defp maybe_trigger_history_fetch(model, return_model, current_scroll, max_scroll, fallback_fn) do
    fetch_limit = Map.get(model, :logs_fetch_limit, 1000)
    loading? = Map.get(model, :loading_history, false)

    if current_scroll == 0 and max_scroll > 0 and fetch_limit < 10000 and not loading? do
      new_limit = min(fetch_limit + 1000, 10000)

      load_model =
        return_model
        |> Map.put(:logs_fetch_limit, new_limit)
        |> Map.put(:loading_history, true)
        |> Map.put(:logs_len_before_history_load, length(Map.get(model, :logs, [])))

      {load_model, [{:command, {:load_history, new_limit}}]}
    else
      fallback_fn.()
    end
  end

  def get_raw_index_at_scroll(displayed_logs, scroll_y, inner_width) do
    {idx, _offset} = ViewHelper.find_wrapped_line_offset(displayed_logs, scroll_y, inner_width)
    idx
  end

  defp move_visual_line_cursor(idx) when is_integer(idx), do: idx
  defp move_visual_line_cursor({idx, _col}) when is_integer(idx), do: idx
  defp move_visual_line_cursor(_), do: 0
end
