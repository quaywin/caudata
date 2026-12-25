defmodule Caudata.UI.ViewHelper do
  @moduledoc """
  Shared helper functions for calculations and state lookup in the UI layer.
  """
  alias ExRatatui.Layout.Rect
  alias Caudata.UI.Cache
  alias Caudata.UI.RowLayout

  @sidebar_width 38

  @doc """
  Single source of truth for the sidebar panel width in columns.
  """
  def sidebar_width, do: @sidebar_width

  @doc """
  Computes the outer rectangle for the logs pane based on terminal size and fullscreen state.
  """
  def logs_area_rect(state) do
    width = Map.get(state, :width, 80)
    height = Map.get(state, :height, 24)
    main_height = max(1, height - 2)

    if Map.get(state, :logs_full_screen, false) do
      %Rect{x: 0, y: 0, width: width, height: main_height}
    else
      %Rect{
        x: @sidebar_width,
        y: 0,
        width: max(0, width - @sidebar_width),
        height: main_height
      }
    end
  end

  @doc """
  Computes the outer rectangle for the sidebar panel.
  """
  def sidebar_area_rect(state) do
    height = Map.get(state, :height, 24)
    main_height = max(1, height - 2)

    if Map.get(state, :logs_full_screen, false) do
      %Rect{x: 0, y: 0, width: 0, height: 0}
    else
      %Rect{
        x: 0,
        y: 0,
        width: min(@sidebar_width, Map.get(state, :width, 80)),
        height: main_height
      }
    end
  end

  @doc """
  Returns whether soft-wrapping is enabled for the logs pane (defaults to `true`).
  """
  def logs_wrap?(state), do: Map.get(state, :logs_wrap, true)

  @doc """
  Computes the inner rectangle for a widget pane by subtracting borders.
  """
  def inner_rect(%Rect{} = rect) do
    %Rect{
      x: rect.x + 1,
      y: rect.y + 1,
      width: max(0, rect.width - 2),
      height: max(0, rect.height - 2)
    }
  end

  @doc """
  Checks if a container struct represents a custom file log.
  """
  def file_container?(container) do
    case container do
      %{image: image, id: id} ->
        image == "file" or String.starts_with?(to_string(id), "file:")

      _ ->
        false
    end
  end

  @doc """
  Checks if a container struct represents a system service (systemd or launchd).
  """
  def service_container?(container) do
    case container do
      %{image: image, id: id} ->
        image in ["systemd", "launchd"] or
          String.starts_with?(to_string(id), "systemd:") or
          String.starts_with?(to_string(id), "launchd:")

      _ ->
        false
    end
  end

  @doc """
  Checks if a container struct represents a Docker container vs a custom file or system service.
  """
  def docker_container?(container) do
    case container do
      %{image: _image, id: _id} ->
        not file_container?(container) and not service_container?(container)

      _ ->
        false
    end
  end

  @doc """
  Filters a list of containers into Docker containers only.
  """
  def filter_docker_containers(containers) when is_list(containers) do
    Enum.filter(containers, &docker_container?/1)
  end

  def filter_docker_containers(_), do: []

  @doc """
  Filters a list of containers into System Services only (systemd/launchd).
  """
  def filter_system_services(containers) when is_list(containers) do
    Enum.filter(containers, &service_container?/1)
  end

  def filter_system_services(_), do: []

  @doc """
  Calculates the starting row index for windowed list scrolling.
  """
  def scroll_start_row(selected_idx, display_limit)
      when is_integer(selected_idx) and is_integer(display_limit) do
    if selected_idx >= display_limit, do: selected_idx - display_limit + 1, else: 0
  end

  def scroll_start_row(_selected_idx, _display_limit), do: 0

  @doc """
  Calculates the scroll offset to keep the selected item centered in the viewport.
  """
  def centered_scroll_y(selected_idx, total_count, inner_height)
      when is_integer(total_count) and is_integer(inner_height) do
    cond do
      total_count <= inner_height -> 0
      is_nil(selected_idx) -> 0
      true -> max(0, min(selected_idx - div(inner_height, 2), total_count - inner_height))
    end
  end

  def centered_scroll_y(_selected_idx, _total_count, _inner_height), do: 0

  @doc """
  Slices an enumerable or list into a visible window based on selected index and display limit.
  """
  def window_slice(items, selected_idx, display_limit) when is_list(items) do
    start = scroll_start_row(selected_idx, display_limit)
    Enum.slice(items, start, display_limit)
  end

  def window_slice(_items, _selected_idx, _display_limit), do: []

  @doc """
  Calculates the new index when navigating a list with bounded limits (0 to total - 1).
  Supports :up, :down, :home, :end, :page_up, :page_down, "k", "j", "g", "G", "scroll_up", "scroll_down".
  """
  def navigate_bounded_index(current_idx, key, total, page_step \\ 10) do
    max_idx = max(0, total - 1)
    idx = min(max(0, current_idx || 0), max_idx)

    case key do
      k when k in [:up, "k", "K", "scroll_up"] ->
        max(0, idx - 1)

      k when k in [:down, "j", "J", "scroll_down"] ->
        min(max_idx, idx + 1)

      k when k in [:home, "g"] ->
        0

      k when k in [:end, "G"] ->
        max_idx

      k when k in [:page_up, :pageup] ->
        max(0, idx - page_step)

      k when k in [:page_down, :pagedown] ->
        min(max_idx, idx + page_step)

      _ ->
        idx
    end
  end

  @doc """
  Computes the inner width of a popup based on terminal width and popup percent.
  """
  def popup_inner_width(width, percent) do
    max(10, div(width * percent, 100) - 4)
  end

  @doc """
  Renders a vertical list of form input fields with active indicator and optional password masking.
  """
  def render_form_fields(fields_config, fields_map, active_focus_idx) do
    Enum.with_index(fields_config)
    |> Enum.flat_map(fn {{key, label}, index} ->
      active = active_focus_idx == index
      prefix = if active, do: "> ", else: "  "
      label_color = if active, do: :cyan, else: :white
      value_color = if active, do: :green, else: :white
      value = Map.get(fields_map || %{}, key, "")

      masked_value =
        if key == "password", do: String.duplicate("*", String.length(value)), else: value

      display_value = if active, do: masked_value <> "█", else: masked_value

      [
        ExRatatui.Text.Line.new([
          ExRatatui.Text.Span.new(prefix),
          ExRatatui.Text.Span.new(label, style: %ExRatatui.Style{fg: label_color})
        ]),
        ExRatatui.Text.Line.new([
          ExRatatui.Text.Span.new("    "),
          ExRatatui.Text.Span.new(display_value, style: %ExRatatui.Style{fg: value_color})
        ])
      ]
    end)
  end

  @doc """
  Renders save and cancel action buttons with focus styling.
  """
  def render_action_buttons(
        save_active,
        cancel_active,
        save_label \\ "Save Connection",
        cancel_label \\ "Cancel"
      ) do
    ExRatatui.Text.Line.new([
      ExRatatui.Text.Span.new(
        if(save_active, do: "> [ #{save_label} ]   ", else: "  [ #{save_label} ]   "),
        style: %ExRatatui.Style{fg: if(save_active, do: :green, else: :white)}
      ),
      ExRatatui.Text.Span.new(
        if(cancel_active, do: "> [ #{cancel_label} ]", else: "  [ #{cancel_label} ]"),
        style: %ExRatatui.Style{fg: if(cancel_active, do: :red, else: :white)}
      )
    ])
  end

  @doc """
  Applies standard keyboard text editing (:paste, :backspace, :delete, Ctrl+U, Ctrl+W, :char, single character) to a string.
  Returns `{:ok, new_string}` if text changed, or `:ignore` otherwise.
  """
  def handle_text_input(key, key_data, current_val) do
    val = current_val || ""
    modifiers = Map.get(key_data || %{}, :modifiers, []) || []

    cond do
      # Ctrl+U: clear entire line
      "ctrl" in modifiers and (key == "u" or (key == :char and Map.get(key_data, :char) == "u")) ->
        {:ok, ""}

      # Ctrl+W: delete previous word
      "ctrl" in modifiers and (key == "w" or (key == :char and Map.get(key_data, :char) == "w")) ->
        trimmed = String.trim_trailing(val)

        case String.split(trimmed, ~r/\s+/) do
          [] -> {:ok, ""}
          [_single] -> {:ok, ""}
          words -> {:ok, Enum.join(Enum.slice(words, 0..-2//1), " ") <> " "}
        end

      key == :paste ->
        text = Map.get(key_data, :content, "")
        {:ok, val <> text}

      key in [:backspace, :delete] ->
        {:ok, String.slice(val, 0..-2//1)}

      key == :char ->
        char = Map.get(key_data, :char, "")

        if is_binary(char) and char != "" and "ctrl" not in modifiers and "alt" not in modifiers do
          {:ok, val <> char}
        else
          :ignore
        end

      is_binary(key) and byte_size(key) == 1 and "ctrl" not in modifiers and
          "alt" not in modifiers ->
        {:ok, val <> key}

      true ->
        :ignore
    end
  end

  @doc """
  Cycles focus index forward or backward for form fields with wrap-around.
  Returns `{:ok, new_idx}` if key is navigation (:up, :down, :tab), or `:ignore` otherwise.
  """
  def cycle_focus_index(current_idx, key, is_shift, total_count)
      when is_integer(current_idx) and is_integer(total_count) and total_count > 0 do
    cond do
      key in [:down, :tab] and not is_shift ->
        {:ok, rem(current_idx + 1, total_count)}

      key == :up or (key == :tab and is_shift) ->
        {:ok, rem(current_idx - 1 + total_count, total_count)}

      true ->
        :ignore
    end
  end

  def cycle_focus_index(_current_idx, _key, _is_shift, _total_count), do: :ignore

  @doc """
  Returns the logs list, optionally filtered by regex, or a fallback message if empty.
  """
  def get_displayed_logs(model) do
    {logs_len, hd_log} =
      case {Map.get(model, :logs_first_seq), Map.get(model, :logs_last_seq), model.logs} do
        {first_seq, last_seq, _} when is_integer(first_seq) and is_integer(last_seq) ->
          {max(0, last_seq - first_seq + 1), {first_seq, last_seq}}

        {_, _, [%{seq: seq} | _]} ->
          {length(model.logs), seq}

        {_, _, [first | _]} when is_map(first) ->
          {length(model.logs), Map.get(first, :timestamp) || Map.get(first, :message)}

        {_, _, [first | _]} ->
          {length(model.logs), first}

        _ ->
          {if(is_list(model.logs), do: length(model.logs), else: 0), nil}
      end

    cache_key =
      {model.filter_regex, Map.get(model, :log_level_filter, :all), model.selected_container_id,
       logs_len, hd_log}

    Cache.fetch_latest(:cached_displayed_logs, cache_key, fn ->
      do_get_displayed_logs(model)
    end)
  end

  @doc """
  Returns the active positive search matcher (`%Regex{}`, literal non-empty binary,
  or `nil` when inactive, invalid, or negated with `!`).
  """
  def active_search_matcher(model) do
    raw = Map.get(model, :filter_regex, "")

    if raw == "" or Map.get(model, :filter_error, false) or String.starts_with?(raw, "!") do
      nil
    else
      if regex_metachars?(raw) do
        Cache.fetch_latest(:compiled_filter_regex, raw, fn ->
          case Regex.compile(raw) do
            {:ok, compiled} -> compiled
            _ -> nil
          end
        end)
      else
        raw
      end
    end
  end

  defp regex_metachars?(query) do
    String.contains?(query, [
      ".",
      "\\",
      "^",
      "$",
      "*",
      "+",
      "?",
      "(",
      ")",
      "[",
      "]",
      "{",
      "}",
      "|"
    ])
  end

  defp do_get_displayed_logs(model) do
    level_filter = Map.get(model, :log_level_filter, :all)

    level_filtered_logs =
      case level_filter do
        :info -> filter_logs_by_predicate(model.logs, fn _is_err, sev -> sev == 2 end)
        :warn -> filter_logs_by_predicate(model.logs, fn _is_err, sev -> sev == 3 end)
        :error -> filter_logs_by_predicate(model.logs, fn is_err, sev -> sev >= 4 or is_err end)
        :fatal -> filter_logs_by_predicate(model.logs, fn is_err, sev -> sev >= 5 or is_err end)
        _ -> model.logs
      end

    filtered_logs =
      if model.filter_regex != "" and not model.filter_error do
        {is_negative, query} =
          if String.starts_with?(model.filter_regex, "!") do
            {true, String.slice(model.filter_regex, 1..-1//1)}
          else
            {false, model.filter_regex}
          end

        if query == "" do
          level_filtered_logs
        else
          if regex_metachars?(query) do
            re =
              Cache.fetch_latest(:compiled_filter_regex, query, fn ->
                case Regex.compile(query) do
                  {:ok, compiled} -> compiled
                  _ -> nil
                end
              end)

            if re do
              Enum.filter(level_filtered_logs, fn
                %{message: msg} ->
                  if is_negative, do: not Regex.match?(re, msg), else: Regex.match?(re, msg)

                line when is_binary(line) ->
                  if is_negative, do: not Regex.match?(re, line), else: Regex.match?(re, line)
              end)
            else
              level_filtered_logs
            end
          else
            first_seq = Map.get(model, :logs_first_seq)
            last_seq = Map.get(model, :logs_last_seq)

            narrow_cache_scope =
              if is_integer(first_seq) and is_integer(last_seq) do
                {
                  Map.get(model, :selected_profile_id),
                  Map.get(model, :selected_container_id),
                  Map.get(model, :logs_stream_gen),
                  first_seq,
                  last_seq,
                  level_filter
                }
              else
                nil
              end

            # Narrowing incremental search: when typing forward (e.g. "err" -> "erro"),
            # filter the previous matched subset instead of re-scanning all 10k lines.
            source_base =
              if is_negative or is_nil(narrow_cache_scope) do
                level_filtered_logs
              else
                case Process.get(:narrow_search_cache) do
                  {^narrow_cache_scope, prev_query, prev_results}
                  when is_binary(prev_query) and prev_query != "" ->
                    if String.starts_with?(query, prev_query),
                      do: prev_results,
                      else: level_filtered_logs

                  _ ->
                    level_filtered_logs
                end
              end

            results =
              Enum.filter(source_base, fn
                %{message: msg} ->
                  if is_negative,
                    do: not String.contains?(msg, query),
                    else: String.contains?(msg, query)

                line when is_binary(line) ->
                  if is_negative,
                    do: not String.contains?(line, query),
                    else: String.contains?(line, query)
              end)

            if not is_negative and not is_nil(narrow_cache_scope) do
              Process.put(:narrow_search_cache, {narrow_cache_scope, query, results})
            end

            results
          end
        end
      else
        level_filtered_logs
      end

    normalized =
      case filtered_logs do
        [%{timestamp: _, stream: _, message: _} | _] = already_normalized ->
          already_normalized

        other ->
          Enum.map(other, fn
            %{timestamp: ts, stream: stream, message: msg} ->
              %{timestamp: ts, stream: stream, message: msg}

            line when is_binary(line) ->
              %{timestamp: nil, stream: :stdout, message: line}
          end)
      end

    cond do
      is_nil(model.selected_container_id) ->
        [
          %{
            timestamp: nil,
            stream: :stdout,
            message: "No container selected. Select a container in the sidebar to view logs."
          }
        ]

      normalized == [] ->
        [%{timestamp: nil, stream: :stdout, message: "No logs captured yet."}]

      true ->
        normalized
    end
  end

  @doc """
  Computes the available height for logs display based on UI mode.
  """
  def get_logs_pane_height(model) do
    inner_height = max(0, model.height - 4)

    if model.mode == :searching or model.filter_regex != "" do
      max(0, inner_height - 2)
    else
      inner_height
    end
  end

  @doc """
  Maps a connection status to a corresponding terminal UI color.
  """
  def status_color(:connected), do: :green
  def status_color(:connecting), do: :yellow
  def status_color(:disconnected), do: :red
  def status_color(:disabled), do: :dark_gray
  def status_color(_), do: :white

  @doc """
  Builds the wrap chunk cache tag for the current UI state, or `nil` if sequence
  bounds are unavailable.
  """
  def wrap_cache_tag(state) do
    case {Map.get(state, :logs_first_seq), Map.get(state, :logs_last_seq)} do
      {first_seq, last_seq} when is_integer(first_seq) and is_integer(last_seq) ->
        source_scope = {
          Map.get(state, :selected_profile_id),
          Map.get(state, :selected_container_id),
          Map.get(state, :logs_stream_gen)
        }

        {first_seq, last_seq, Map.get(state, :filter_regex, ""),
         Map.get(state, :log_level_filter, :all), source_scope}

      _ ->
        nil
    end
  end

  @doc """
  Builds or fetches a cached `%Caudata.UI.RowLayout{}` for `displayed_logs` within `state`.
  """
  def build_row_layout(state, displayed_logs, wrap_width \\ nil, total_count \\ nil) do
    w = wrap_width || get_logs_inner_width(state)
    wrap? = logs_wrap?(state)

    cache_tag = wrap_cache_tag(state)

    cache_key =
      case cache_tag do
        nil -> nil
        tag -> {:tag, tag}
      end

    seq_range =
      case cache_tag do
        {first_seq, last_seq, "", :all, source_scope} ->
          if not is_nil(Map.get(state, :selected_container_id)) do
            {first_seq, last_seq, source_scope}
          end

        _ ->
          nil
      end

    opts =
      [wrap: wrap?, cache_key: cache_key]
      |> then(fn o -> if total_count != nil, do: Keyword.put(o, :count, total_count), else: o end)
      |> then(fn o -> if seq_range != nil, do: Keyword.put(o, :seq_range, seq_range), else: o end)

    RowLayout.build(displayed_logs, w, opts)
  end

  @doc """
  Computes the maximum vertical scroll offset for `displayed_logs` within `state`.
  """
  def get_max_scroll(state, displayed_logs) do
    logs_height = get_logs_pane_height(state)
    layout = build_row_layout(state, displayed_logs)
    max(0, RowLayout.total_rows(layout) - logs_height)
  end

  @doc """
  Finds `{raw_index, line_offset}` corresponding to `target_line` in `lines`
  using the prefix-sum `RowLayout` binary search (O(log n)).
  """
  def find_wrapped_line_offset(lines, target_line, width, lines_len \\ nil, cache_tag \\ nil)
  def find_wrapped_line_offset([], _target_line, _width, _lines_len, _cache_tag), do: {0, 0}

  def find_wrapped_line_offset(_lines, target_line, _width, _lines_len, _cache_tag)
      when target_line <= 0 do
    {0, 0}
  end

  def find_wrapped_line_offset(lines, target_line, width, lines_len, cache_tag) do
    w = max(1, width)
    len = lines_len || if is_list(lines), do: length(lines), else: 0

    key =
      if cache_tag != nil do
        {:tag, cache_tag, len}
      else
        nil
      end

    lines
    |> RowLayout.build(w, wrap: true, count: len, cache_key: key)
    |> RowLayout.row_to_log_offset(target_line)
  end

  @doc """
  Counts the total number of lines when wrapping lines of a given width.
  """
  def count_wrapped_lines(lines, width, lines_len \\ nil, cache_tag \\ nil)
  def count_wrapped_lines([], _width, _lines_len, _cache_tag), do: 0

  def count_wrapped_lines(lines, width, lines_len, cache_tag) do
    w = max(1, width)
    len = lines_len || if is_list(lines), do: length(lines), else: 0

    key =
      if cache_tag != nil do
        {:tag, cache_tag, len}
      else
        nil
      end

    lines
    |> RowLayout.build(w, wrap: true, count: len, cache_key: key)
    |> RowLayout.total_rows()
  end

  @doc """
  Calculates the wrapped lines count for a single string line.
  """
  def visual_line_count(line, width), do: RowLayout.line_row_count(line, width)

  @doc """
  Pre-wraps a list of structured spans into multiple lines of spans of a given maximum width.
  """
  def wrap_spans(spans, width) do
    Caudata.Native.wrap_spans(spans, max(1, width))
  end

  @doc """
  Copies the given text to the system clipboard using native OS commands.
  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  def copy_to_clipboard(text) when is_binary(text) do
    if Application.get_env(:caudata, :env) == :test do
      :ok
    else
      case :os.type() do
        {:unix, :darwin} ->
          try_port("pbcopy", [], text)

        {:unix, :linux} ->
          cond do
            System.find_executable("xclip") ->
              try_port("xclip", ["-selection", "clipboard"], text)

            System.find_executable("xsel") ->
              try_port("xsel", ["--clipboard", "--input"], text)

            System.find_executable("wl-copy") ->
              try_port("wl-copy", [], text)

            true ->
              {:error, :no_clipboard_tool}
          end

        {:win32, _} ->
          try_port("clip", [], text)

        _ ->
          {:error, :unsupported_os}
      end
    end
  end

  @doc """
  Reads the system clipboard and returns the text, or an error.
  """
  def paste_from_clipboard do
    if Application.get_env(:caudata, :env) == :test do
      {:ok, "mocked_paste_data"}
    else
      case :os.type() do
        {:unix, :darwin} ->
          run_command("pbpaste", [])

        {:unix, :linux} ->
          cond do
            System.find_executable("xclip") ->
              run_command("xclip", ["-selection", "clipboard", "-o"])

            System.find_executable("xsel") ->
              run_command("xsel", ["--clipboard", "--output"])

            System.find_executable("wl-paste") ->
              run_command("wl-paste", [])

            true ->
              {:error, :no_clipboard_tool}
          end

        {:win32, _} ->
          run_command("powershell.exe", ["-Command", "Get-Clipboard"])

        _ ->
          {:error, :unsupported_os}
      end
    end
  end

  @doc """
  Helper to detect if a key press is the paste hotkey.
  Supports:
  - "P" uppercase character (user preference for 1-character hotkey)
  - Ctrl+V combination
  - Explicit paste key/atom
  """
  def paste_key?(key_data) do
    key = Map.get(key_data, :key)

    key == :paste or
      (key == :char and Map.get(key_data, :char) == "P") or
      (key == :char and Map.get(key_data, :char) in ["v", "V"] and ctrl_pressed?(key_data))
  end

  @doc """
  Helper to detect if a key press is the Ctrl+C quit hotkey.
  """
  def ctrl_c_key?(key_data) do
    key = Map.get(key_data, :key)
    char = Map.get(key_data, :char)

    ctrl_pressed?(key_data) and
      ((key == :char and char in ["c", "C"]) or key in ["c", "C", :c])
  end

  @doc """
  Helper to check if Ctrl key or modifier is present in key_data.
  """
  def ctrl_pressed?(key_data) do
    modifiers = Map.get(key_data, :modifiers, []) || []

    "ctrl" in modifiers or "Ctrl" in modifiers or :ctrl in modifiers or
      Map.get(key_data, :ctrl, false) == true
  end

  defp run_command(cmd, args) do
    case System.find_executable(cmd) do
      nil ->
        {:error, :command_not_found}

      _path ->
        case System.cmd(cmd, args) do
          {output, 0} -> {:ok, String.trim_trailing(output)}
          _ -> {:error, :command_failed}
        end
    end
  rescue
    _ -> {:error, :execution_failed}
  end

  defp try_port(cmd, args, input) do
    case System.find_executable(cmd) do
      nil ->
        {:error, :command_not_found}

      path ->
        try do
          port = Port.open({:spawn_executable, path}, [:binary, {:args, args}])
          Port.command(port, input)
          Port.close(port)
          :ok
        rescue
          _ ->
            {:error, :port_failed}
        end
    end
  end

  @doc """
  Starts a server worker for a profile if one is not already running.
  """
  def start_worker_if_needed(profile) do
    if Application.get_env(:caudata, :env) == :test do
      :ok
    else
      if Map.get(profile, :enabled, true) do
        case Caudata.ServerSupervisor.lookup_worker(profile.id) do
          {:error, :not_found} ->
            _ = Caudata.ServerSupervisor.start_worker(profile)
            :ok

          _ ->
            :ok
        end
      else
        :ok
      end
    end
  end

  @doc """
  Finds the index in `old_logs` where the overlap with `new_logs` starts.
  Specifically, it finds the smallest index `i` such that the suffix of `old_logs`
  starting at `i` is a prefix of `new_logs`.
  Returns `nil` if there is no overlap or if list is empty.
  """
  def find_overlap_index([], _new_logs), do: nil
  def find_overlap_index(_old_logs, []), do: nil

  def find_overlap_index(old_logs, new_logs) do
    if old_logs == new_logs do
      0
    else
      first_new = hd(new_logs)

      case Enum.find_index(old_logs, &(&1 == first_new)) do
        nil ->
          nil

        idx ->
          remaining_old = Enum.drop(old_logs, idx)

          if List.starts_with?(new_logs, remaining_old) do
            idx
          else
            old_logs
            |> Stream.with_index()
            |> Stream.drop(idx + 1)
            |> Stream.filter(fn {item, _i} -> item == first_new end)
            |> Enum.find_value(fn {_item, i} ->
              rem_old = Enum.drop(old_logs, i)
              if List.starts_with?(new_logs, rem_old), do: i, else: nil
            end)
          end
      end
    end
  end

  @doc """
  Gets the currently selected container struct based on profile and container IDs in model state.
  """
  def get_selected_container(state) do
    profiles = Map.get(state, :profiles, [])
    selected_profile_id = Map.get(state, :selected_profile_id)
    selected_profile = Enum.find(profiles, &(&1.id == selected_profile_id))

    if selected_profile do
      containers = Map.get(Map.get(state, :containers, %{}), selected_profile.id, [])
      selected_container_id = Map.get(state, :selected_container_id)

      Enum.find(
        containers,
        &(to_string(&1.id) == to_string(selected_container_id))
      )
    end
  end

  @doc """
  Checks if the currently selected container is a Docker container.
  """
  def selected_container_is_docker?(state) do
    container = get_selected_container(state)
    container != nil and docker_container?(container)
  end

  @doc """
  Computes the inner width of the logs pane based on fullscreen state.
  """
  def get_logs_inner_width(model) do
    width =
      if Map.get(model, :logs_full_screen, false) do
        max(0, model.width - 2)
      else
        max(0, model.width - (@sidebar_width + 2))
      end

    prefix_width = if Map.get(model, :show_timestamps, false), do: 22, else: 2

    max(1, width - prefix_width)
  end

  @doc """
  Gets the list of enabled containers and services for a profile.
  """
  def get_enabled_containers(profile, containers) do
    if is_nil(profile) or is_nil(containers) do
      []
    else
      disabled_set = MapSet.new(profile.disabled_containers || [], &to_string/1)
      enabled_services_set = MapSet.new(Map.get(profile, :enabled_services) || [], &to_string/1)

      Enum.filter(containers, fn c ->
        id_str = to_string(c.id)
        name_str = to_string(c.name)

        if service_container?(c) do
          MapSet.member?(enabled_services_set, id_str) or
            MapSet.member?(enabled_services_set, name_str)
        else
          not MapSet.member?(disabled_set, id_str) and
            not MapSet.member?(disabled_set, name_str)
        end
      end)
    end
  end

  @doc """
  Computes the selection range for line-level selecting/visual mode.
  """
  def get_selection_range(%{mode: :selecting, visual_anchor: anchor, visual_cursor: cursor})
      when is_integer(anchor) and is_integer(cursor) do
    if anchor <= cursor, do: anchor..cursor, else: cursor..anchor
  end

  def get_selection_range(_state), do: nil

  @doc """
  Computes normalized `{start_pos, end_pos_exclusive}` bounds for `:char` selection mode.
  """
  def get_char_selection_bounds(%{
        mode: :selecting,
        selection_kind: :char,
        visual_anchor: anchor,
        visual_cursor: cursor
      })
      when is_tuple(anchor) and is_tuple(cursor) do
    Caudata.UI.LogsSelection.char_range_bounds(anchor, cursor, true)
  end

  def get_char_selection_bounds(_state), do: nil

  defp filter_logs_by_predicate(logs, pred) do
    Enum.filter(logs, fn
      %{is_err: is_err, severity: sev} when not is_nil(is_err) and not is_nil(sev) ->
        pred.(is_err, sev)

      %{message: msg} ->
        {is_err, sev} = Caudata.UI.LogFormatter.line_severity_meta(msg)
        pred.(is_err, sev)

      line when is_binary(line) ->
        {is_err, sev} = Caudata.UI.LogFormatter.line_severity_meta(line)
        pred.(is_err, sev)

      _ ->
        false
    end)
  end

  @doc """
  Compiles a filter string (stripping any leading `!` negation prefix).
  Returns `{error?, compiled_regex_or_nil}`.
  """
  def compile_filter_regex(value) when is_binary(value) do
    pattern =
      if String.starts_with?(value, "!"),
        do: String.slice(value, 1..-1//1),
        else: value

    if pattern == "" do
      {false, nil}
    else
      case Regex.compile(pattern) do
        {:ok, re} -> {false, re}
        _ -> {true, nil}
      end
    end
  end

  @doc """
  Builds the editable connection fields map for SettingsModal from a Profile struct.
  """
  def connection_fields_for_profile(nil), do: %{}

  def connection_fields_for_profile(profile) do
    if Map.get(profile, :is_local, false) do
      %{"password" => profile.password || ""}
    else
      %{
        "host_name" => profile.host_name || "",
        "port" => to_string(profile.port || 22),
        "user" => profile.user || "",
        "identity_file" => profile.identity_file || "",
        "password" => profile.password || ""
      }
    end
  end

  @doc """
  Formats network speed in bytes/sec into human readable format (B/s, KB/s, MB/s, GB/s).
  """
  def format_speed(nil), do: "0 B/s"

  def format_speed(bytes) when is_integer(bytes) and bytes >= 1024 * 1024 * 1024 do
    "#{Float.round(bytes / (1024 * 1024 * 1024), 1)} GB/s"
  end

  def format_speed(bytes) when is_integer(bytes) and bytes >= 1024 * 1024 do
    "#{Float.round(bytes / (1024 * 1024), 1)} MB/s"
  end

  def format_speed(bytes) when is_integer(bytes) and bytes >= 1024 do
    "#{Float.round(bytes / 1024, 1)} KB/s"
  end

  def format_speed(bytes) when is_integer(bytes) and bytes >= 0 do
    "#{bytes} B/s"
  end

  def format_speed(_), do: "0 B/s"

  @doc """
  Formats a byte count into docker-stats style units (`45.2MiB`, `1.94GiB`).
  """
  defdelegate format_bytes(bytes), to: Caudata.ContainerStats
end
