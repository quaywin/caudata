defmodule Caudata.UI.App do
  @moduledoc """
  The canonical ExRatatui UI application for Caudata.
  Renders the sidebar, logs stream, filter bar, and manual connection profile modal.
  Delegates key processing to KeyHandler, rendering to Renderer, and helper lookups to ViewHelper.
  """
  use ExRatatui.App
  require Logger

  alias Caudata.UI.ViewHelper
  alias Caudata.UI.KeyHandler
  alias Caudata.UI.Renderer

  @env Application.compile_env(:caudata, :env, :prod)

  # Model Definition

  @impl true
  def mount(opts) do
    # No interval timer. Tick is scheduled on-demand.

    # Subscribe to static updates if PubSub is running
    if Process.whereis(Caudata.PubSub) do
      Phoenix.PubSub.subscribe(Caudata.PubSub, "config:profiles")
      Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")
    end

    {width, height} =
      if Keyword.get(opts, :terminal, false) do
        case ExRatatui.terminal_size() do
          {w, h} ->
            {Keyword.get(opts, :width, w), Keyword.get(opts, :height, h)}

          _ ->
            {Keyword.get(opts, :width, 80), Keyword.get(opts, :height, 24)}
        end
      else
        {Keyword.get(opts, :width, 80), Keyword.get(opts, :height, 24)}
      end

    profiles = Caudata.ConfigManager.list_profiles()

    # Auto-connect enabled servers at startup (first immediately, stagger remaining in batches)
    enabled_profiles = Enum.filter(profiles, &Map.get(&1, :enabled, true))

    case enabled_profiles do
      [first | rest] ->
        ViewHelper.start_worker_if_needed(first)

        if rest != [] do
          if @env == :test do
            Enum.each(rest, &ViewHelper.start_worker_if_needed/1)
          else
            Process.send_after(self(), {:connect_profile_batch, rest}, 150)
          end
        end

      [] ->
        :ok
    end

    selected_id =
      case profiles do
        [first | _] ->
          first.id

        _ ->
          nil
      end

    state = %{
      profiles: profiles,
      selected_profile_id: selected_id,
      selected_container_id: nil,
      selected_container_name: nil,
      active_panel: :sidebar,
      sidebar_focus: :servers,
      containers: %{},
      metrics: %{},
      logs: [],
      logs_first_seq: nil,
      logs_last_seq: nil,
      logs_stream_gen: nil,
      logs_count: 0,
      logs_scroll_y: :bottom,
      logs_scroll_x: 0,
      logs_wrap: true,
      logs_fetch_limit: 100,
      show_timestamps: false,
      loading_history: false,
      loading_history_ticks: 0,
      logs_len_before_history_load: 0,
      new_logs_since_pin: 0,
      pinned_total_seen: nil,
      statuses: %{},
      filter_regex: "",
      filter_error: false,
      freeze: false,
      modal_visible: false,
      modal_type: :select_ssh,
      ssh_config_profiles: [],
      delete_server_id: nil,
      modal_selected_index: 0,
      modal_focus_index: 0,
      modal_error: nil,
      modal_fields: %{
        "id" => "",
        "host_name" => "",
        "user" => "",
        "port" => "22",
        "identity_file" => "",
        "password" => ""
      },
      drop_counts: %{},
      buffer_sizes: %{},
      active_field: nil,
      mode: :browsing,
      width: width,
      height: height,
      terminal: Keyword.get(opts, :terminal, false),
      settings_selected_profile_idx: 0,
      settings_focus: :servers,
      settings_container_idx: 0,
      settings_service_idx: 0,
      settings_custom_log_idx: 0,
      settings_connection_focus_idx: 0,
      settings_connection_fields: %{},
      settings_ts_enabled: false,
      settings_ts_auth_key: "",
      settings_ts_hostname: "caudata",
      settings_input_active: false,
      settings_input_value: "",
      settings_service_search: "",
      settings_service_search_active: false,
      settings_status_msg: nil,
      logs_dirty: true,
      logs_full_screen: false,
      update_available: nil,
      last_key: nil,
      last_key_time: 0,
      consecutive_key_count: 0,
      visual_anchor: nil,
      visual_cursor: nil,
      selection_kind: :line,
      mouse_drag_auto_scroll: nil,
      mouse_drag_gen: 0,
      scrollbar_dragging: false,
      scrollbar_grab_offset: 0,
      last_click: nil,
      last_ui_render_ms: nil,
      flush_frame_scheduled: false,
      pointer_shape: :default,
      notification: nil,
      tick_scheduled: false,
      container_action_modal_selected_index: 0,
      container_inspect_data: "",
      container_inspect_scroll_y: 0,
      help_modal_scroll_y: 0,
      log_level_filter: :all,
      level_filter_modal_selected_index: 0
    }

    state = adjust_log_subscription(nil, state)

    # Asynchronously bootstrap state from running servers
    send(self(), :bootstrap)

    # Check for update in the background if in prod and running inside Burrito release
    if @env == :prod and Code.ensure_loaded?(Burrito.Util.Args) and
         Burrito.Util.Args.get_bin_path() != :not_in_burrito do
      parent = self()

      Task.start(fn ->
        case Caudata.CLI.check_for_update() do
          {:update_available, tag_name} ->
            send(parent, {:update_available, tag_name})

          _ ->
            :ok
        end
      end)
    end

    {:ok, state}
  end

  @impl true
  def handle_event(%ExRatatui.Event.Resize{width: w, height: h}, state) do
    new_state =
      state
      |> Map.put(:width, w)
      |> Map.put(:height, h)
      |> Map.put(:scrollbar_dragging, false)
      |> Map.put(:flush_frame_scheduled, false)
      |> Map.put(:last_ui_render_ms, System.monotonic_time(:millisecond))

    {:noreply, new_state}
  end

  def handle_event(%ExRatatui.Event.Key{code: code, modifiers: modifiers}, state) do
    key_data = KeyHandler.normalize_key(code, modifiers)

    now = System.monotonic_time(:millisecond)
    last_key = Map.get(state, :last_key)
    last_key_time = Map.get(state, :last_key_time, 0)
    consecutive_key_count = Map.get(state, :consecutive_key_count, 0)

    new_consecutive_count =
      if last_key == code and now - last_key_time < 250 do
        consecutive_key_count + 1
      else
        1
      end

    state = %{
      state
      | last_key: code,
        last_key_time: now,
        consecutive_key_count: new_consecutive_count
    }

    KeyHandler.handle_key_event(key_data, state)
    |> process_key_event_result(state)
  end

  def handle_event(%ExRatatui.Event.Paste{content: text}, state) do
    key_data = %{key: :paste, content: text}

    KeyHandler.handle_key_event(key_data, state)
    |> process_key_event_result(state)
  end

  def handle_event(%ExRatatui.Event.Mouse{kind: "moved"} = mouse, state) do
    new_shape = Caudata.UI.Components.LogsPane.MouseHandler.pointer_shape_at(mouse, state)
    old_shape = Map.get(state, :pointer_shape, :default)

    if new_shape != old_shape do
      {:noreply, Map.put(state, :pointer_shape, new_shape), render?: false, pointer: new_shape}
    else
      {:noreply, state, render?: false}
    end
  end

  def handle_event(%ExRatatui.Event.Mouse{} = mouse, state) do
    old_shape = Map.get(state, :pointer_shape, :default)

    result =
      Caudata.UI.Components.LogsPane.MouseHandler.handle_mouse(mouse, state)
      |> process_key_event_result(state)

    case result do
      {:noreply, new_state} ->
        new_shape = Caudata.UI.Components.LogsPane.MouseHandler.pointer_shape_at(mouse, new_state)
        new_state = Map.put(new_state, :pointer_shape, new_shape)

        coalescible? =
          mouse.kind in ["scroll_up", "scroll_down", "scroll_left", "scroll_right", "drag"]

        maybe_coalesce_mouse_render(new_state, old_shape, new_shape, coalescible?)

      other ->
        other
    end
  end

  def handle_event(_event, state) do
    {:noreply, state}
  end

  defp process_key_event_result(key_handler_result, state) do
    case key_handler_result do
      {new_state, []} ->
        noreply(state, new_state)

      {new_state, [{:command, :quit}]} ->
        {:stop, new_state}

      {new_state, [{:dispatch_docker_action, action}]} ->
        state_after_action = dispatch_docker_action(action, new_state)
        noreply(state, state_after_action)

      {new_state, [{:command, command}]}
      when is_tuple(command) and elem(command, 0) == :load_history ->
        new_limit = elem(command, 1)
        target_scroll = if tuple_size(command) >= 3, do: elem(command, 2), else: nil
        source_id = current_source_id(new_state)

        {logs, logs_first_seq, logs_last_seq, logs_stream_gen, logs_count, scroll_y,
         visual_cursor, visual_anchor} =
          if source_id && Process.whereis(Caudata.LogStore) do
            {new_logs, win_meta} =
              Caudata.LogStore.get_snapshot_window(Caudata.LogStore, source_id, new_limit)

            new_count = window_count(win_meta)
            m = new_count - new_state.logs_len_before_history_load

            if m > 0 do
              displayed_before =
                if new_state.logs == [], do: [], else: ViewHelper.get_displayed_logs(new_state)

              after_state = %{
                new_state
                | logs: new_logs,
                  logs_first_seq: win_meta.first_seq,
                  logs_last_seq: win_meta.last_seq,
                  logs_stream_gen: win_meta.gen,
                  logs_count: new_count
              }

              displayed_after = ViewHelper.get_displayed_logs(after_state)

              m_displayed = length(displayed_after) - length(displayed_before)

              inner_width = ViewHelper.get_logs_inner_width(new_state)
              prepended_displayed = Enum.take(displayed_after, m_displayed)
              prepended_wrapped = ViewHelper.count_wrapped_lines(prepended_displayed, inner_width)

              logs_height = ViewHelper.get_logs_pane_height(new_state)

              wrapped_after_count =
                ViewHelper.count_wrapped_lines(
                  displayed_after,
                  inner_width,
                  nil,
                  ViewHelper.wrap_cache_tag(after_state)
                )

              new_max_scroll = max(0, wrapped_after_count - logs_height)

              new_scroll =
                cond do
                  not is_nil(target_scroll) ->
                    target_scroll

                  new_state.logs_scroll_y == :bottom ->
                    :bottom

                  true ->
                    min(new_max_scroll, max(0, new_state.logs_scroll_y + prepended_wrapped - 1))
                end

              vc =
                shift_visual_pos(new_state.mode, new_state.visual_cursor, m_displayed)

              va =
                shift_visual_pos(new_state.mode, new_state.visual_anchor, m_displayed)

              {new_logs, win_meta.first_seq, win_meta.last_seq, win_meta.gen, new_count,
               new_scroll, vc, va}
            else
              default_scroll =
                if not is_nil(target_scroll), do: target_scroll, else: new_state.logs_scroll_y

              {new_state.logs, Map.get(new_state, :logs_first_seq),
               Map.get(new_state, :logs_last_seq), Map.get(new_state, :logs_stream_gen),
               Map.get(new_state, :logs_count, 0), default_scroll, new_state.visual_cursor,
               new_state.visual_anchor}
            end
          else
            default_scroll =
              if not is_nil(target_scroll), do: target_scroll, else: new_state.logs_scroll_y

            {new_state.logs, Map.get(new_state, :logs_first_seq),
             Map.get(new_state, :logs_last_seq), Map.get(new_state, :logs_stream_gen),
             Map.get(new_state, :logs_count, 0), default_scroll, new_state.visual_cursor,
             new_state.visual_anchor}
          end

        final_state = %{
          new_state
          | logs: logs,
            logs_first_seq: logs_first_seq,
            logs_last_seq: logs_last_seq,
            logs_stream_gen: logs_stream_gen,
            logs_count: logs_count,
            logs_scroll_y: scroll_y,
            visual_cursor: visual_cursor,
            visual_anchor: visual_anchor,
            loading_history: false
        }

        noreply(state, final_state)

      {new_state, _other_commands} ->
        noreply(state, new_state)
    end
  end

  @impl true
  def handle_info(message, state) do
    case message do
      {:connect_profile_batch, batch} ->
        {now, rest} = Enum.split(batch, 3)

        Enum.each(now, fn profile ->
          ViewHelper.start_worker_if_needed(profile)
          sync_worker_active(profile.id, profile.id == state.selected_profile_id)
        end)

        if rest != [] do
          Process.send_after(self(), {:connect_profile_batch, rest}, 150)
        end

        {:noreply, state, render?: false}

      :bootstrap ->
        profiles = state.profiles

        {statuses, containers, metrics} =
          Enum.reduce(profiles, {%{}, %{}, %{}}, fn p,
                                                    {status_acc, containers_acc, metrics_acc} ->
            case Caudata.ServerSupervisor.lookup_worker(p.id) do
              {:ok, pid} ->
                status = Caudata.ServerWorker.get_status(pid)
                conts = Caudata.ServerWorker.get_containers(pid)
                mets = Caudata.ServerWorker.get_metrics(pid)

                {Map.put(status_acc, p.id, status), Map.put(containers_acc, p.id, conts),
                 Map.put(metrics_acc, p.id, mets)}

              _ ->
                {Map.put(status_acc, p.id, :disconnected), Map.put(containers_acc, p.id, []),
                 Map.put(metrics_acc, p.id, nil)}
            end
          end)

        {sizes, drops} =
          if src_id = current_source_id(state) do
            if Process.whereis(Caudata.LogStore) do
              stats = Caudata.LogStore.get_stats(src_id)
              {Map.put(%{}, src_id, stats.size), Map.put(%{}, src_id, stats.drop_count)}
            else
              {%{}, %{}}
            end
          else
            {%{}, %{}}
          end

        new_state =
          %{
            state
            | statuses: statuses,
              containers: containers,
              metrics: metrics,
              buffer_sizes: Map.merge(state.buffer_sizes, sizes),
              drop_counts: Map.merge(state.drop_counts, drops)
          }
          |> maybe_auto_select_container()

        Enum.each(profiles, fn p ->
          sync_worker_active(p.id, p.id == new_state.selected_profile_id)
        end)

        noreply(state, new_state)

      :tick ->
        state = %{state | tick_scheduled: false}
        # Get the enabled containers for the selected profile
        enabled_conts_for_profile =
          case Enum.find(state.profiles, &(&1.id == state.selected_profile_id)) do
            nil ->
              []

            profile ->
              containers = Map.get(state.containers, profile.id, [])
              Caudata.UI.ViewHelper.get_enabled_containers(profile, containers)
          end

        # Auto-select first container of selected profile if none selected
        {selected_container_id, selected_container_name, logs_scroll_y} =
          if is_nil(state.selected_container_id) and state.selected_profile_id do
            case enabled_conts_for_profile do
              [first_container | _] ->
                case Caudata.ServerSupervisor.lookup_worker(state.selected_profile_id) do
                  {:ok, pid} ->
                    Task.start(fn ->
                      try do
                        GenServer.call(
                          pid,
                          {:stream_container_logs, first_container.id},
                          10_000
                        )
                      catch
                        :exit, _ -> :ok
                      end
                    end)

                    :ok

                  _ ->
                    :ok
                end

                {first_container.id, first_container.name, :bottom}

              _ ->
                {state.selected_container_id, state.selected_container_name, state.logs_scroll_y}
            end
          else
            {state.selected_container_id, state.selected_container_name, state.logs_scroll_y}
          end

        # Auto-pin snapshot when scrolled up or actively selecting so live logs do not
        # thrash ETS reads or shift the user's text selection.
        pinned? =
          not state.loading_history and
            (is_integer(logs_scroll_y) or state.mode == :selecting)

        # If logs are dirty (and not pinned) or we are loading history, fetch latest snapshot
        {new_logs, new_first_seq, new_last_seq, new_stream_gen, new_count, logs_dirty} =
          if state.selected_profile_id && not state.freeze && not pinned? &&
               (state.logs_dirty or state.loading_history) do
            source_id =
              if selected_container_id do
                "#{state.selected_profile_id}/#{selected_container_id}"
              else
                state.selected_profile_id
              end

            if Process.whereis(Caudata.LogStore) do
              prev_last_seq = Map.get(state, :logs_last_seq)
              prev_gen = Map.get(state, :logs_stream_gen)

              can_delta? =
                not state.loading_history and
                  selected_container_id == state.selected_container_id and
                  is_integer(prev_last_seq) and not is_nil(prev_gen) and state.logs != [] and
                  Map.get(state, :logs_count, -1) ==
                    window_count(%{
                      first_seq: Map.get(state, :logs_first_seq),
                      last_seq: prev_last_seq
                    })

              if can_delta? do
                case Caudata.LogStore.get_snapshot_delta(
                       Caudata.LogStore,
                       source_id,
                       prev_last_seq,
                       prev_gen,
                       state.logs_fetch_limit
                     ) do
                  {:unchanged, _win_meta} ->
                    {state.logs, Map.get(state, :logs_first_seq), prev_last_seq, prev_gen,
                     Map.get(state, :logs_count, 0), false}

                  {:delta, new_entries, win_meta} ->
                    target_count = window_count(win_meta)
                    combined_len = Map.get(state, :logs_count, 0) + length(new_entries)
                    drop = max(0, combined_len - target_count)
                    base = if drop > 0, do: Enum.drop(state.logs, drop), else: state.logs
                    merged = base ++ new_entries

                    {merged, win_meta.first_seq, win_meta.last_seq, win_meta.gen, target_count,
                     false}

                  {:reset, fetched_logs, win_meta} ->
                    {fetched_logs, win_meta.first_seq, win_meta.last_seq, win_meta.gen,
                     window_count(win_meta), false}
                end
              else
                {fetched_logs, win_meta} =
                  Caudata.LogStore.get_snapshot_window(
                    Caudata.LogStore,
                    source_id,
                    state.logs_fetch_limit
                  )

                {fetched_logs, win_meta.first_seq, win_meta.last_seq, win_meta.gen,
                 window_count(win_meta), false}
              end
            else
              {state.logs, Map.get(state, :logs_first_seq), Map.get(state, :logs_last_seq),
               Map.get(state, :logs_stream_gen), Map.get(state, :logs_count, 0), false}
            end
          else
            {state.logs, Map.get(state, :logs_first_seq), Map.get(state, :logs_last_seq),
             Map.get(state, :logs_stream_gen), Map.get(state, :logs_count, 0), state.logs_dirty}
          end

        # Handle loading_history state machine transitions to avoid flashing/jumping:
        loading_ticks = if state.loading_history, do: state.loading_history_ticks + 1, else: 0

        {logs, final_first_seq, final_last_seq, final_stream_gen, final_count, loading_history,
         scroll_y, visual_cursor, visual_anchor} =
          if state.loading_history do
            cond do
              new_count > state.logs_len_before_history_load ->
                displayed_before =
                  if state.logs == [], do: [], else: ViewHelper.get_displayed_logs(state)

                after_state = %{
                  state
                  | logs: new_logs,
                    logs_first_seq: new_first_seq,
                    logs_last_seq: new_last_seq,
                    logs_stream_gen: new_stream_gen,
                    logs_count: new_count,
                    selected_container_id: selected_container_id
                }

                displayed_after = ViewHelper.get_displayed_logs(after_state)

                m_displayed = length(displayed_after) - length(displayed_before)

                inner_width = ViewHelper.get_logs_inner_width(state)
                prepended_displayed = Enum.take(displayed_after, m_displayed)

                prepended_wrapped =
                  ViewHelper.count_wrapped_lines(prepended_displayed, inner_width)

                logs_height = ViewHelper.get_logs_pane_height(state)

                wrapped_after_count =
                  ViewHelper.count_wrapped_lines(
                    displayed_after,
                    inner_width,
                    nil,
                    ViewHelper.wrap_cache_tag(after_state)
                  )

                new_max_scroll = max(0, wrapped_after_count - logs_height)

                new_scroll =
                  case state.logs_scroll_y do
                    :bottom -> :bottom
                    val -> min(new_max_scroll, max(0, val + prepended_wrapped - 1))
                  end

                # Adjust visual cursor/anchor by the number of newly prepended logs
                vc = shift_visual_pos(state.mode, state.visual_cursor, m_displayed)
                va = shift_visual_pos(state.mode, state.visual_anchor, m_displayed)

                {new_logs, new_first_seq, new_last_seq, new_stream_gen, new_count, false,
                 new_scroll, vc, va}

              loading_ticks >= 8 ->
                # Timeout: fallback to currently displayed logs
                {state.logs, Map.get(state, :logs_first_seq), Map.get(state, :logs_last_seq),
                 Map.get(state, :logs_stream_gen), Map.get(state, :logs_count, 0), false,
                 logs_scroll_y, state.visual_cursor, state.visual_anchor}

              true ->
                # Still loading: keep showing old logs to prevent flashing
                {state.logs, Map.get(state, :logs_first_seq), Map.get(state, :logs_last_seq),
                 Map.get(state, :logs_stream_gen), Map.get(state, :logs_count, 0), true,
                 logs_scroll_y, state.visual_cursor, state.visual_anchor}
            end
          else
            if pinned? do
              {state.logs, Map.get(state, :logs_first_seq), Map.get(state, :logs_last_seq),
               Map.get(state, :logs_stream_gen), Map.get(state, :logs_count, 0), false,
               logs_scroll_y, state.visual_cursor, state.visual_anchor}
            else
              {new_logs, new_first_seq, new_last_seq, new_stream_gen, new_count, false, :bottom,
               nil, nil}
            end
          end

        # Decrement notification tick if active
        notification =
          case state.notification do
            {msg, ticks} when ticks > 1 -> {msg, ticks - 1}
            _ -> nil
          end

        new_state = %{
          state
          | selected_container_id: selected_container_id,
            selected_container_name: selected_container_name,
            logs: logs,
            logs_first_seq: final_first_seq,
            logs_last_seq: final_last_seq,
            logs_stream_gen: final_stream_gen,
            logs_count: final_count,
            logs_scroll_y: scroll_y,
            loading_history: loading_history,
            loading_history_ticks: loading_ticks,
            logs_dirty: logs_dirty,
            notification: notification,
            visual_cursor: visual_cursor,
            visual_anchor: visual_anchor
        }

        noreply(state, new_state)

      {:update_available, tag_name} ->
        {:noreply, %{state | update_available: tag_name}}

      {:profiles_updated, all_profiles} ->
        {:noreply, %{state | profiles: all_profiles}}

      {:status_updated, server_id, status} ->
        new_containers =
          if status == :disconnected do
            Map.put(state.containers, server_id, [])
          else
            state.containers
          end

        new_metrics =
          if status != :connected do
            Map.put(state.metrics, server_id, nil)
          else
            state.metrics
          end

        new_state = %{
          state
          | statuses: Map.put(state.statuses, server_id, status),
            containers: new_containers,
            metrics: new_metrics
        }

        if Map.get(state, :logs_full_screen, false) do
          {:noreply, new_state, render?: false}
        else
          {:noreply, new_state}
        end

      {:metrics_updated, server_id, metrics} ->
        {:noreply, %{state | metrics: Map.put(state.metrics, server_id, metrics)}, render?: false}

      {:containers_updated, server_id, containers} ->
        new_state = %{state | containers: Map.put(state.containers, server_id, containers)}

        new_state =
          new_state
          |> maybe_reconcile_selected_container(server_id)
          |> maybe_auto_select_container()

        switched? = new_state.selected_container_id != state.selected_container_id

        if not switched? and
             (server_id != state.selected_profile_id or Map.get(state, :logs_full_screen, false)) do
          {:noreply, new_state, render?: false}
        else
          {:noreply, new_state}
        end

      {:container_rebuilt, server_id, name, old_id, new_id} ->
        new_state =
          if state.selected_profile_id == server_id &&
               ((not is_nil(old_id) and
                   to_string(state.selected_container_id) == to_string(old_id)) ||
                  (state.selected_container_name == name && name != nil)) do
            transition_to_rebuilt_container(state, server_id, name, new_id)
          else
            state
          end

        {:noreply, new_state}

      {:docker_action_result, server_id, container_id, container_name, action, res} ->
        case res do
          {:ok, output} ->
            if action == :inspect do
              new_state = %{
                state
                | modal_visible: true,
                  modal_type: :container_inspect,
                  container_inspect_data: output,
                  container_inspect_scroll_y: 0,
                  notification: {"Loaded inspect details for #{container_name}", 25}
              }

              {:noreply, new_state}
            else
              action_str = String.capitalize(to_string(action))
              notif = "#{action_str} succeeded on #{container_name}"

              new_state =
                if action == :remove and state.selected_profile_id == server_id and
                     to_string(state.selected_container_id) == to_string(container_id) do
                  remaining =
                    state.containers
                    |> Map.get(server_id, [])
                    |> Enum.reject(&(to_string(&1.id) == to_string(container_id)))

                  cleared = %{
                    state
                    | containers: Map.put(state.containers, server_id, remaining),
                      selected_container_id: nil,
                      selected_container_name: nil,
                      logs: [],
                      logs_first_seq: nil,
                      logs_last_seq: nil,
                      logs_stream_gen: nil,
                      logs_count: 0,
                      mode: if(state.mode == :selecting, do: :browsing, else: state.mode),
                      visual_anchor: nil,
                      visual_cursor: nil,
                      notification: {notif, 30}
                  }

                  next = maybe_auto_select_container(cleared, state)

                  if is_nil(next.selected_container_id) and
                       Process.whereis(Caudata.ServerRegistry) do
                    case Caudata.ServerSupervisor.lookup_worker(server_id) do
                      {:ok, pid} -> Caudata.ServerWorker.clear_active_container(pid)
                      _ -> :ok
                    end
                  end

                  next
                else
                  %{state | notification: {notif, 30}}
                end

              {:noreply, new_state}
            end

          {:error, reason} ->
            notif = "Failed to #{action} #{container_name}: #{inspect(reason)}"
            {:noreply, %{state | notification: {notif, 35}}}
        end

      {:logs_updated, source_id, %{size: size, drop_count: drops}} ->
        current_src = current_source_id(state)
        is_current? = source_id == current_src
        pinned? = is_integer(state.logs_scroll_y) or state.mode == :selecting

        {new_since_pin, pinned_total_seen} =
          if is_current? and pinned? do
            prev_total =
              case Map.get(state, :pinned_total_seen) do
                val when is_integer(val) ->
                  val

                nil ->
                  Map.get(state.buffer_sizes, source_id, 0) +
                    Map.get(state.drop_counts, source_id, 0)
              end

            cur_total = size + drops
            delta = max(0, cur_total - prev_total)
            {Map.get(state, :new_logs_since_pin, 0) + delta, cur_total}
          else
            {0, nil}
          end

        logs_dirty = state.logs_dirty || (is_current? and not pinned?)

        tick_scheduled =
          if is_current? and not pinned? and not state.freeze and
               not Map.get(state, :tick_scheduled, false) do
            Process.send_after(self(), :tick, 33)
            true
          else
            Map.get(state, :tick_scheduled, false)
          end

        new_state = %{
          state
          | buffer_sizes: Map.put(state.buffer_sizes, source_id, size),
            drop_counts: Map.put(state.drop_counts, source_id, drops),
            logs_dirty: logs_dirty,
            tick_scheduled: tick_scheduled,
            new_logs_since_pin: new_since_pin,
            pinned_total_seen: pinned_total_seen
        }

        {:noreply, new_state, render?: false}

      {:logs_cleared, source_id} ->
        new_state =
          if source_id == current_source_id(state) do
            %{
              state
              | logs: [],
                logs_first_seq: nil,
                logs_last_seq: nil,
                logs_stream_gen: nil,
                logs_count: 0,
                buffer_sizes: Map.delete(state.buffer_sizes, source_id),
                drop_counts: Map.delete(state.drop_counts, source_id),
                logs_scroll_y: :bottom,
                logs_dirty: false
            }
          else
            %{
              state
              | buffer_sizes: Map.delete(state.buffer_sizes, source_id),
                drop_counts: Map.delete(state.drop_counts, source_id)
            }
          end

        {:noreply, new_state}

      {:select_profile, profile_id} ->
        {new_state, []} = KeyHandler.select_item({:server, profile_id}, state)
        {:noreply, adjust_log_subscription(state, new_state)}

      {:validation_result, server_id, path, result} ->
        profile = Enum.find(state.profiles, &(&1.id == server_id))

        if profile do
          case result do
            :ok ->
              custom_logs = profile.custom_logs || []
              new_custom_logs = custom_logs ++ [path]

              case Caudata.ConfigManager.update_profile(server_id, %{custom_logs: new_custom_logs}) do
                {:ok, updated_profile} ->
                  new_profiles =
                    Enum.map(state.profiles, fn p ->
                      if p.id == server_id, do: updated_profile, else: p
                    end)

                  {:noreply,
                   %{
                     state
                     | profiles: new_profiles,
                       settings_status_msg: "Added path: #{path}"
                   }}

                {:error, reason} ->
                  {:noreply,
                   %{state | settings_status_msg: "Error: Failed to save: #{inspect(reason)}"}}
              end

            {:error, reason} when reason in [:not_connected, :closed, :timeout] ->
              custom_logs = profile.custom_logs || []
              new_custom_logs = custom_logs ++ [path]

              case Caudata.ConfigManager.update_profile(server_id, %{custom_logs: new_custom_logs}) do
                {:ok, updated_profile} ->
                  new_profiles =
                    Enum.map(state.profiles, fn p ->
                      if p.id == server_id, do: updated_profile, else: p
                    end)

                  {:noreply,
                   %{
                     state
                     | profiles: new_profiles,
                       settings_status_msg:
                         "Added path (unvalidated: server is not connected or timed out)"
                   }}

                {:error, save_reason} ->
                  {:noreply,
                   %{
                     state
                     | settings_status_msg: "Error: Failed to save: #{inspect(save_reason)}"
                   }}
              end

            {:error, :not_readable_or_not_found} ->
              {:noreply, %{state | settings_status_msg: "Error: File not found or not readable"}}

            {:error, reason} ->
              {:noreply, %{state | settings_status_msg: "Error: #{inspect(reason)}"}}
          end
        else
          {:noreply, state}
        end

      {:select_container, server_id, container_id} ->
        {new_state, []} =
          KeyHandler.select_item({:container, server_id, container_id, nil}, state)

        {:noreply, adjust_log_subscription(state, new_state)}

      {:update_filter, value} ->
        {error, _compiled} = ViewHelper.compile_filter_regex(value)
        {:noreply, %{state | filter_regex: value, filter_error: error}}

      :toggle_freeze ->
        {:noreply, %{state | freeze: not state.freeze}}

      :flush_ui_frame ->
        now = System.monotonic_time(:millisecond)

        {:noreply,
         state
         |> Map.put(:flush_frame_scheduled, false)
         |> Map.put(:last_ui_render_ms, now)}

      {:mouse_drag_tick, gen} ->
        Caudata.UI.Components.LogsPane.MouseHandler.handle_drag_tick(state, gen)
        |> process_key_event_result(state)

      :mouse_drag_tick ->
        Caudata.UI.Components.LogsPane.MouseHandler.handle_drag_tick(state)
        |> process_key_event_result(state)

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    if Map.get(state, :terminal, false) do
      self_pid = self()

      spawn(fn ->
        ref = Process.monitor(self_pid)

        receive do
          {:DOWN, ^ref, :process, ^self_pid, _reason} ->
            Caudata.SignalHandler.stop_servers_and_halt(1_500)
        after
          2000 ->
            Caudata.SignalHandler.stop_servers_and_halt(1_500)
        end
      end)
    end

    :ok
  end

  defp noreply(old_state, new_state) do
    new_state = adjust_log_subscription(old_state, new_state)

    new_state =
      if new_state.notification && not Map.get(new_state, :tick_scheduled, false) do
        Process.send_after(self(), :tick, 100)
        %{new_state | tick_scheduled: true}
      else
        new_state
      end

    {:noreply, new_state}
  end

  defp update_freeze_state(state) do
    case state.logs_scroll_y do
      :bottom ->
        excess_limit? = Map.get(state, :logs_fetch_limit, 1000) > 1000
        needs_unfreeze? = state.freeze

        had_pin? =
          Map.get(state, :new_logs_since_pin, 0) > 0 or Map.get(state, :pinned_total_seen) != nil

        state =
          if had_pin? and state.mode != :selecting do
            %{state | new_logs_since_pin: 0, pinned_total_seen: nil}
          else
            state
          end

        if excess_limit? or needs_unfreeze? do
          state = %{
            state
            | freeze: false,
              logs_dirty: true,
              logs_fetch_limit: min(Map.get(state, :logs_fetch_limit, 1000), 1000)
          }

          if not Map.get(state, :tick_scheduled, false) do
            Process.send_after(self(), :tick, 33)
            %{state | tick_scheduled: true}
          else
            state
          end
        else
          state
        end

      _val ->
        state
    end
  end

  defp adjust_log_subscription(old_state, new_state) do
    old_profile = if old_state, do: Map.get(old_state, :selected_profile_id), else: nil
    new_profile = Map.get(new_state, :selected_profile_id)

    if old_profile != new_profile do
      if old_profile, do: sync_worker_active(old_profile, false)
      if new_profile, do: sync_worker_active(new_profile, true)
    end

    old_source = if old_state, do: current_source_id(old_state), else: nil
    new_source = current_source_id(new_state)

    new_state =
      if old_source != new_source do
        if old_source && Process.whereis(Caudata.PubSub) do
          Phoenix.PubSub.unsubscribe(Caudata.PubSub, "logs:#{old_source}")
        end

        if new_source && Process.whereis(Caudata.PubSub) do
          Phoenix.PubSub.subscribe(Caudata.PubSub, "logs:#{new_source}")
        end

        # Force log fetch and reset scroll/freeze/pin on source change
        %{
          new_state
          | logs_dirty: true,
            freeze: false,
            logs_scroll_y: :bottom,
            logs_scroll_x: 0,
            new_logs_since_pin: 0,
            pinned_total_seen: nil,
            scrollbar_dragging: false
        }
      else
        new_state
      end

    update_freeze_state(new_state)
  end

  defp transition_to_rebuilt_container(state, server_id, name, new_id) do
    source_id = "#{server_id}/#{new_id}"

    {initial_logs, win_meta} =
      if Process.whereis(Caudata.LogStore) do
        Caudata.LogStore.get_snapshot_window(
          Caudata.LogStore,
          source_id,
          state.logs_fetch_limit
        )
      else
        {[], %{first_seq: nil, last_seq: nil, gen: nil, size: 0, drop_count: 0}}
      end

    new_state = %{
      state
      | selected_container_id: new_id,
        selected_container_name: name,
        logs: initial_logs,
        logs_first_seq: win_meta.first_seq,
        logs_last_seq: win_meta.last_seq,
        logs_stream_gen: win_meta.gen,
        logs_count: window_count(win_meta),
        mode: if(state.mode == :selecting, do: :browsing, else: state.mode),
        visual_anchor: nil,
        visual_cursor: nil,
        loading_history: false,
        loading_history_ticks: 0,
        logs_len_before_history_load: 0,
        buffer_sizes: Map.put(state.buffer_sizes, source_id, win_meta.size),
        drop_counts: Map.put(state.drop_counts, source_id, win_meta.drop_count)
    }

    adjust_log_subscription(state, new_state)
  end

  defp maybe_reconcile_selected_container(state, server_id) do
    if state.selected_profile_id == server_id and
         not is_nil(state.selected_container_id) and
         not is_nil(state.selected_container_name) do
      profile = Enum.find(state.profiles, &(&1.id == server_id))
      containers = Map.get(state.containers, server_id, [])
      enabled_containers = Caudata.UI.ViewHelper.get_enabled_containers(profile, containers)

      current_present? =
        Enum.any?(
          enabled_containers,
          &(to_string(&1.id) == to_string(state.selected_container_id))
        )

      if current_present? do
        state
      else
        case Enum.find(
               enabled_containers,
               &(to_string(&1.name) == to_string(state.selected_container_name))
             ) do
          nil ->
            state

          replacement ->
            if Process.whereis(Caudata.ServerRegistry) do
              case Caudata.ServerSupervisor.lookup_worker(server_id) do
                {:ok, pid} ->
                  Task.start(fn ->
                    try do
                      GenServer.call(pid, {:stream_container_logs, replacement.id}, 10_000)
                    catch
                      :exit, _ -> :ok
                    end
                  end)

                _ ->
                  :ok
              end
            end

            transition_to_rebuilt_container(
              state,
              server_id,
              to_string(replacement.name),
              to_string(replacement.id)
            )
        end
      end
    else
      state
    end
  end

  defp maybe_auto_select_container(state, prev_state \\ nil) do
    sub_from = prev_state || state

    if is_nil(state.selected_container_id) and state.selected_profile_id do
      profile = Enum.find(state.profiles, &(&1.id == state.selected_profile_id))
      containers = Map.get(state.containers, state.selected_profile_id, [])
      enabled_containers = Caudata.UI.ViewHelper.get_enabled_containers(profile, containers)

      case enabled_containers do
        [first_container | _] ->
          {new_state, _cmds} =
            KeyHandler.select_item(
              {:container, state.selected_profile_id, first_container.id, first_container.name},
              state
            )

          adjust_log_subscription(sub_from, new_state)

        _ ->
          if prev_state, do: adjust_log_subscription(sub_from, state), else: state
      end
    else
      state
    end
  end

  defp sync_worker_active(profile_id, active?) do
    if Process.whereis(Caudata.ServerRegistry) do
      case Caudata.ServerSupervisor.lookup_worker(profile_id) do
        {:ok, pid} -> Caudata.ServerWorker.set_active(pid, active?)
        _ -> :ok
      end
    end
  end

  defp current_source_id(state) do
    cond do
      state.selected_profile_id && state.selected_container_id ->
        "#{state.selected_profile_id}/#{state.selected_container_id}"

      state.selected_profile_id ->
        state.selected_profile_id

      true ->
        nil
    end
  end

  defp dispatch_docker_action(action, model) do
    profile_id = model.selected_profile_id
    container_id = model.selected_container_id
    container_name = model.selected_container_name || container_id

    if profile_id && container_id && Process.whereis(Caudata.ServerSupervisor) do
      case Caudata.ServerSupervisor.lookup_worker(profile_id) do
        {:ok, worker_pid} ->
          action_name = String.capitalize(to_string(action))
          notif_msg = "Executing #{action_name} on #{container_name}..."

          caller = self()

          Task.start(fn ->
            res = Caudata.ServerWorker.exec_container_action(worker_pid, action, container_id)

            send(
              caller,
              {:docker_action_result, profile_id, container_id, container_name, action, res}
            )
          end)

          %{model | notification: {notif_msg, 35}}

        _ ->
          %{model | notification: {"Server not connected", 25}}
      end
    else
      model
    end
  end

  @impl true
  def render(state, frame) do
    Renderer.render(state, frame)
  end

  defp shift_visual_pos(:selecting, {idx, col}, delta) when is_integer(idx) do
    {max(0, idx + delta), col}
  end

  defp shift_visual_pos(:selecting, idx, delta) when is_integer(idx) do
    max(0, idx + delta)
  end

  defp shift_visual_pos(_mode, pos, _delta), do: pos

  defp maybe_coalesce_mouse_render(new_state, old_shape, new_shape, true) do
    now = System.monotonic_time(:millisecond)
    last_render = Map.get(new_state, :last_ui_render_ms)

    if is_nil(last_render) or now - last_render >= 16 do
      updated =
        new_state
        |> Map.put(:last_ui_render_ms, now)
        |> Map.put(:flush_frame_scheduled, false)

      if new_shape != old_shape do
        {:noreply, updated, pointer: new_shape}
      else
        {:noreply, updated}
      end
    else
      elapsed = max(0, now - last_render)

      updated =
        if Map.get(new_state, :flush_frame_scheduled, false) do
          new_state
        else
          Process.send_after(self(), :flush_ui_frame, max(1, 16 - elapsed))
          Map.put(new_state, :flush_frame_scheduled, true)
        end

      if new_shape != old_shape do
        {:noreply, updated, render?: false, pointer: new_shape}
      else
        {:noreply, updated, render?: false}
      end
    end
  end

  defp maybe_coalesce_mouse_render(new_state, old_shape, new_shape, false) do
    now = System.monotonic_time(:millisecond)

    updated =
      new_state
      |> Map.put(:last_ui_render_ms, now)
      |> Map.put(:flush_frame_scheduled, false)

    if new_shape != old_shape do
      {:noreply, updated, pointer: new_shape}
    else
      {:noreply, updated}
    end
  end

  defp window_count(%{first_seq: first_seq, last_seq: last_seq})
       when is_integer(first_seq) and is_integer(last_seq) and last_seq >= first_seq do
    last_seq - first_seq + 1
  end

  defp window_count(_), do: 0
end
