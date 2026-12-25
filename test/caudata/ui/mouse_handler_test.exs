defmodule Caudata.UI.Components.LogsPane.MouseHandlerTest do
  use ExUnit.Case, async: true

  alias Caudata.UI.Components.LogsPane.MouseHandler
  alias ExRatatui.Event.Mouse

  setup do
    state = %{
      width: 100,
      height: 30,
      logs_full_screen: false,
      active_panel: :sidebar,
      logs: [
        %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line 0: Server started"},
        %{
          timestamp: "2026-08-04T10:00:01Z",
          stream: "stdout",
          message: "Line 1: Connecting to DB"
        },
        %{timestamp: "2026-08-04T10:00:02Z", stream: "stdout", message: "Line 2: DB Connected"},
        %{
          timestamp: "2026-08-04T10:00:03Z",
          stream: "stdout",
          message: "Line 3: Processing requests"
        },
        %{
          timestamp: "2026-08-04T10:00:04Z",
          stream: "stdout",
          message: "Line 4: Request completed"
        }
      ],
      logs_scroll_y: :bottom,
      logs_fetch_limit: 100,
      loading_history: false,
      loading_history_ticks: 0,
      logs_len_before_history_load: 0,
      selected_container_id: "container-1",
      selected_container_name: "app",
      filter_regex: "",
      filter_error: false,
      mode: :browsing,
      visual_anchor: nil,
      visual_cursor: nil,
      freeze: false,
      modal_visible: false,
      modal_type: nil,
      settings_focus: :servers,
      settings_selected_profile_idx: 0,
      container_action_modal_selected_index: 0,
      notification: nil,
      profiles: [
        %{
          id: "server-1",
          host_name: "10.0.0.1",
          enabled: true,
          disabled_containers: MapSet.new()
        },
        %{id: "server-2", host_name: "10.0.0.2", enabled: true, disabled_containers: MapSet.new()}
      ],
      containers: %{
        "server-1" => [
          %{id: "container-1", name: "app", image: "nginx", state: "running"},
          %{id: "container-2", name: "db", image: "postgres", state: "running"}
        ]
      },
      selected_profile_id: "server-1",
      statuses: %{"server-1" => :connected, "server-2" => :connected},
      buffer_sizes: %{},
      drop_counts: %{}
    }

    {:ok, state: state}
  end

  test "hit testing inside_area? correctly identifies coordinates", %{state: state} do
    logs_area = MouseHandler.get_logs_area(state)
    sidebar_area = MouseHandler.get_sidebar_area(state)

    assert MouseHandler.inside_area?(%Mouse{x: 10, y: 5}, sidebar_area) == true
    assert MouseHandler.inside_area?(%Mouse{x: 50, y: 5}, logs_area) == true
    assert MouseHandler.inside_area?(%Mouse{x: 10, y: 5}, logs_area) == false
  end

  test "mouse click inside server list selects server", %{state: state} do
    # Server 2 is at row 2 (inner y=2)
    event = %Mouse{kind: "down", button: "left", x: 10, y: 2}
    {new_state, []} = MouseHandler.handle_mouse(event, state)
    assert new_state.active_panel == :sidebar
    assert new_state.sidebar_focus == :servers
    assert new_state.selected_profile_id == "server-2"
  end

  test "mouse click inside container list selects container", %{state: state} do
    # In height 28 sidebar, box1 height=8 (y=0..7). box2 inner starts at y=9.
    # Container 2 "db" is at row 1 (y=10)
    event = %Mouse{kind: "down", button: "left", x: 10, y: 10}
    {new_state, []} = MouseHandler.handle_mouse(event, state)
    assert new_state.active_panel == :sidebar
    assert new_state.sidebar_focus == :containers
    assert new_state.selected_container_id == "container-2"
    assert new_state.selected_container_name == "db"
  end

  test "mouse click inside logs pane activates logs panel and starts visual selection", %{
    state: state
  } do
    event = %Mouse{kind: "down", button: "left", x: 50, y: 2}
    {new_state, []} = MouseHandler.handle_mouse(event, state)

    assert new_state.active_panel == :logs
    assert new_state.mode == :selecting
    assert new_state.visual_anchor != nil
    assert new_state.visual_cursor != nil
    assert new_state.freeze == false
  end

  test "mouse drag updates visual_cursor during selection and auto-copies on release", %{
    state: state
  } do
    # 1. Start selection at row 2
    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 2}
    {state_after_down, []} = MouseHandler.handle_mouse(down_event, state)
    anchor = state_after_down.visual_anchor

    # Single click MouseUp (anchor == cursor) does not auto-copy
    up_event = %Mouse{kind: "up", button: "left", x: 50, y: 2}
    {state_after_single_up, []} = MouseHandler.handle_mouse(up_event, state_after_down)
    assert Map.get(state_after_single_up, :notification) == nil

    # 2. Drag down to row 4
    drag_event = %Mouse{kind: "drag", button: "left", x: 50, y: 4}
    {state_after_drag, []} = MouseHandler.handle_mouse(drag_event, state_after_down)

    assert state_after_drag.mode == :selecting
    assert state_after_drag.visual_anchor == anchor
    assert state_after_drag.visual_cursor != state_after_down.visual_cursor

    # 3. MouseUp after drag (anchor != cursor) triggers auto-copy
    {state_after_drag_up, []} = MouseHandler.handle_mouse(up_event, state_after_drag)
    assert state_after_drag_up.notification != nil

    # 4. Clicking outside in sidebar clears selection and does not copy
    sidebar_down = %Mouse{kind: "down", button: "left", x: 10, y: 5}
    {state_sidebar_down, []} = MouseHandler.handle_mouse(sidebar_down, state_after_drag_up)
    assert state_sidebar_down.mode == :browsing
    assert state_sidebar_down.visual_anchor == nil

    sidebar_up = %Mouse{kind: "up", button: "left", x: 10, y: 5}
    {state_sidebar_up, []} = MouseHandler.handle_mouse(sidebar_up, state_sidebar_down)
    assert state_sidebar_up.mode == :browsing
  end

  test "mouse drag selection auto-scrolls down when dragging past/at the bottom edge", %{
    state: state
  } do
    # 50 log lines, height 15 -> inner height 11
    logs =
      for i <- 0..49,
          do: %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line #{i}"}

    long_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 0}

    # Start selection at top line (y = 1)
    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 1}
    {state_down, []} = MouseHandler.handle_mouse(down_event, long_state)
    assert state_down.mode == :selecting
    assert state_down.logs_scroll_y == 0
    assert state_down.selection_kind == :char
    assert state_down.visual_anchor == {0, 9}
    assert state_down.visual_cursor == {0, 9}

    # Drag to bottom edge (y = 11, which is inner.y + logs_height - 1 = 1 + 11 - 1 = 11)
    drag_to_bottom = %Mouse{kind: "drag", button: "left", x: 50, y: 11}
    {state_bottom, []} = MouseHandler.handle_mouse(drag_to_bottom, state_down)
    assert elem(state_bottom.visual_cursor, 0) == 10

    # Drag further down past bottom (y = 13) -> scrolls logs down and extends visual_cursor
    drag_overshoot = %Mouse{kind: "drag", button: "left", x: 50, y: 13}
    {state_scrolled, []} = MouseHandler.handle_mouse(drag_overshoot, state_bottom)
    assert state_scrolled.logs_scroll_y > 0
    assert elem(state_scrolled.visual_cursor, 0) > elem(state_bottom.visual_cursor, 0)
    assert state_scrolled.visual_anchor == {0, 9}

    # Drag at bottom again -> continues scrolling down
    {state_scrolled_more, []} = MouseHandler.handle_mouse(drag_overshoot, state_scrolled)
    assert state_scrolled_more.logs_scroll_y > state_scrolled.logs_scroll_y
    assert elem(state_scrolled_more.visual_cursor, 0) > elem(state_scrolled.visual_cursor, 0)
  end

  test "mouse drag selection auto-scrolls up when dragging past/at the top edge", %{state: state} do
    # 50 log lines, height 15, scrolled down to scroll_y = 20
    logs =
      for i <- 0..49,
          do: %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line #{i}"}

    scrolled_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 20}

    # Start selection at row y = 5 (inner is y = 1..11)
    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 5}
    {state_down, []} = MouseHandler.handle_mouse(down_event, scrolled_state)
    assert state_down.mode == :selecting
    assert state_down.logs_scroll_y == 20
    assert state_down.selection_kind == :char
    assert state_down.visual_anchor == {24, 9}

    # Drag to top line (y = 1)
    drag_to_top = %Mouse{kind: "drag", button: "left", x: 50, y: 1}
    {state_top, []} = MouseHandler.handle_mouse(drag_to_top, state_down)
    assert elem(state_top.visual_cursor, 0) == 20

    # Drag past top (y = 0) -> scrolls logs up
    drag_overshoot = %Mouse{kind: "drag", button: "left", x: 50, y: 0}
    {state_scrolled, []} = MouseHandler.handle_mouse(drag_overshoot, state_top)
    assert state_scrolled.logs_scroll_y < 20
    assert elem(state_scrolled.visual_cursor, 0) < 20
    assert state_scrolled.visual_anchor == {24, 9}
  end

  test "mouse click on footer triggers shortcut action button", %{state: state} do
    # Footer is at y=29 (height=30)
    # [q] Quit is near x=0
    event = %Mouse{kind: "down", button: "left", x: 1, y: 29}
    {new_state, _cmds} = MouseHandler.handle_mouse(event, state)
    assert new_state != nil
  end

  test "mouse click outside modal backdrop closes modal", %{state: state} do
    modal_state = %{state | modal_visible: true, modal_type: :help}
    # Click at top-left backdrop (x=1, y=1) outside centered popup window
    event = %Mouse{kind: "down", button: "left", x: 1, y: 1}
    {new_state, []} = MouseHandler.handle_mouse(event, modal_state)
    assert new_state.modal_visible == false
  end

  test "mouse scroll_up decrements logs_scroll_y", %{state: state} do
    scroll_state = %{state | logs_scroll_y: 10}
    event = %Mouse{kind: "scroll_up", x: 50, y: 10}
    {new_state, []} = MouseHandler.handle_mouse(event, scroll_state)

    assert new_state.logs_scroll_y == 7
    assert new_state.active_panel == :logs
  end

  test "mouse scroll_down increments logs_scroll_y", %{state: state} do
    scroll_state = %{state | logs_scroll_y: 2}
    event = %Mouse{kind: "scroll_down", x: 50, y: 10}
    {new_state, []} = MouseHandler.handle_mouse(event, scroll_state)

    assert new_state.logs_scroll_y > 2 or new_state.logs_scroll_y == :bottom
    assert new_state.active_panel == :logs
  end

  test "mouse click inside settings modal tab header switches active tab", %{state: state} do
    # Width 100, Height 30. Popup 80%x90% -> x=10..90, y=1..28. Inner x=11, y=2.
    # Line 2 (y=4) has tabs. Tab "SSH Connection" starts around rel_x=14 (x=25).
    settings_state = %{
      state
      | modal_visible: true,
        modal_type: :settings,
        settings_focus: :servers,
        settings_selected_profile_idx: 0
    }

    event = %Mouse{kind: "down", button: "left", x: 28, y: 4}
    {new_state, []} = MouseHandler.handle_mouse(event, settings_state)

    assert new_state.modal_visible == true
    assert new_state.settings_focus == :connection
  end

  test "mouse click inside select_ssh modal selects connection", %{state: state} do
    # Width 100, Height 30. Popup 70%x60% -> width 70, height 18. Center: x=15, y=6.
    # Inner: x=16, y=7. Options start at rel_y=2 -> y=9.
    ssh_state =
      Map.merge(state, %{
        modal_visible: true,
        modal_type: :select_ssh,
        ssh_config_profiles: [
          %Caudata.Profile{id: "s1", host_pattern: "s1", host_name: "1.1.1.1", port: 22}
        ],
        modal_selected_index: 0
      })

    # Click row 1 (Local machine connection, rel_y=3 -> y=10)
    event = %Mouse{kind: "down", button: "left", x: 50, y: 10}
    {new_state, []} = MouseHandler.handle_mouse(event, ssh_state)

    assert new_state.modal_selected_index == 1
  end

  test "mouse scroll inside select_ssh modal moves cursor with bounds", %{state: state} do
    ssh_state =
      Map.merge(state, %{
        modal_visible: true,
        modal_type: :select_ssh,
        ssh_config_profiles: [
          %Caudata.Profile{id: "s1", host_pattern: "s1", host_name: "1.1.1.1", port: 22}
        ],
        modal_selected_index: 0
      })

    # Scroll down moves to index 1
    event_down = %Mouse{kind: "scroll_down", x: 50, y: 10}
    {s1, []} = MouseHandler.handle_mouse(event_down, ssh_state)
    assert s1.modal_selected_index == 1

    # Scroll up moves back to index 0
    event_up = %Mouse{kind: "scroll_up", x: 50, y: 10}
    {s0, []} = MouseHandler.handle_mouse(event_up, s1)
    assert s0.modal_selected_index == 0

    # Scroll up at 0 stays at 0
    {s0_stop, []} = MouseHandler.handle_mouse(event_up, s0)
    assert s0_stop.modal_selected_index == 0
  end

  test "mouse click and scroll inside level_filter modal", %{state: state} do
    lf_state =
      Map.merge(state, %{
        modal_visible: true,
        modal_type: :level_filter,
        level_filter_modal_selected_index: 0,
        log_level_filter: :all
      })

    # Scroll down moves index
    event_down = %Mouse{kind: "scroll_down", x: 50, y: 10}
    {s1, []} = MouseHandler.handle_mouse(event_down, lf_state)
    assert s1.level_filter_modal_selected_index == 1

    # Scroll up moves back
    event_up = %Mouse{kind: "scroll_up", x: 50, y: 10}
    {s0, []} = MouseHandler.handle_mouse(event_up, s1)
    assert s0.level_filter_modal_selected_index == 0

    # Width 100, Height 30. Modal 58%x40% -> width 58, height 12. Center: x=21, y=9.
    # Inner: x=22, y=10. Option 2 (Warn) is at rel_y=4 -> y=14.
    event_click = %Mouse{kind: "down", button: "left", x: 50, y: 14}
    {s_warn, []} = MouseHandler.handle_mouse(event_click, lf_state)
    assert s_warn.modal_visible == false
    assert s_warn.log_level_filter == :warn
  end

  test "mouse scroll inside settings modal tabs", %{state: state} do
    settings_state =
      Map.merge(state, %{
        modal_visible: true,
        modal_type: :settings,
        settings_focus: :servers,
        settings_selected_profile_idx: 0,
        profiles: [
          %Caudata.Profile{id: "s1", host_pattern: "s1"},
          %Caudata.Profile{id: "s2", host_pattern: "s2"}
        ]
      })

    # Scroll down moves profile index
    event_down = %Mouse{kind: "scroll_down", x: 50, y: 10}
    {s1, []} = MouseHandler.handle_mouse(event_down, settings_state)
    assert s1.settings_selected_profile_idx == 1

    # Scroll up moves back to 0
    event_up = %Mouse{kind: "scroll_up", x: 50, y: 10}
    {s0, []} = MouseHandler.handle_mouse(event_up, s1)
    assert s0.settings_selected_profile_idx == 0
  end

  test "continuous auto-scroll down via handle_drag_tick when dragging past bottom edge", %{
    state: state
  } do
    logs =
      for i <- 0..49,
          do: %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line #{i}"}

    long_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 0}

    # Start selection at top line (y = 1)
    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 1}
    {state_down, []} = MouseHandler.handle_mouse(down_event, long_state)

    # Drag past bottom (y = 13)
    drag_overshoot = %Mouse{kind: "drag", button: "left", x: 50, y: 13}
    {state_dragged, []} = MouseHandler.handle_mouse(drag_overshoot, state_down)

    assert state_dragged.mouse_drag_auto_scroll == {:down, 2}
    initial_scroll = state_dragged.logs_scroll_y
    initial_cursor = state_dragged.visual_cursor

    # First timer tick continues scrolling down
    {state_tick1, []} = MouseHandler.handle_drag_tick(state_dragged)
    assert state_tick1.logs_scroll_y > initial_scroll
    assert state_tick1.visual_cursor >= initial_cursor

    # Second timer tick continues scrolling down further
    {state_tick2, []} = MouseHandler.handle_drag_tick(state_tick1)
    assert state_tick2.logs_scroll_y > state_tick1.logs_scroll_y
    assert state_tick2.visual_cursor >= state_tick1.visual_cursor
  end

  test "continuous auto-scroll up via handle_drag_tick when dragging past top edge", %{
    state: state
  } do
    logs =
      for i <- 0..49,
          do: %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line #{i}"}

    scrolled_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 20}

    # Start selection at row y = 5
    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 5}
    {state_down, []} = MouseHandler.handle_mouse(down_event, scrolled_state)

    # Drag past top (y = 0)
    drag_overshoot = %Mouse{kind: "drag", button: "left", x: 50, y: 0}
    {state_dragged, []} = MouseHandler.handle_mouse(drag_overshoot, state_down)

    assert state_dragged.mouse_drag_auto_scroll == {:up, 1}
    initial_scroll = state_dragged.logs_scroll_y

    # First timer tick continues scrolling up
    {state_tick1, []} = MouseHandler.handle_drag_tick(state_dragged)
    assert state_tick1.logs_scroll_y < initial_scroll

    # Second timer tick continues scrolling up further
    {state_tick2, []} = MouseHandler.handle_drag_tick(state_tick1)
    assert state_tick2.logs_scroll_y < state_tick1.logs_scroll_y
  end

  test "dragging back inside logs area cancels mouse_drag_auto_scroll", %{state: state} do
    logs =
      for i <- 0..49,
          do: %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line #{i}"}

    long_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 0}

    # Start selection and drag past bottom
    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 1}
    {state_down, []} = MouseHandler.handle_mouse(down_event, long_state)
    drag_outside = %Mouse{kind: "drag", button: "left", x: 50, y: 13}
    {state_outside, []} = MouseHandler.handle_mouse(drag_outside, state_down)
    assert state_outside.mouse_drag_auto_scroll != nil

    # Drag back inside logs area (y = 5)
    drag_inside = %Mouse{kind: "drag", button: "left", x: 50, y: 5}
    {state_inside, []} = MouseHandler.handle_mouse(drag_inside, state_outside)
    assert state_inside.mouse_drag_auto_scroll == nil

    # Subsequent tick does not change scroll
    {state_after_tick, []} = MouseHandler.handle_drag_tick(state_inside)
    assert state_after_tick.logs_scroll_y == state_inside.logs_scroll_y
  end

  test "mouse up cancels mouse_drag_auto_scroll and copies selection", %{state: state} do
    logs =
      for i <- 0..49,
          do: %{timestamp: "2026-08-04T10:00:00Z", stream: "stdout", message: "Line #{i}"}

    long_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 0}

    down_event = %Mouse{kind: "down", button: "left", x: 50, y: 1}
    {state_down, []} = MouseHandler.handle_mouse(down_event, long_state)
    drag_outside = %Mouse{kind: "drag", button: "left", x: 50, y: 13}
    {state_outside, []} = MouseHandler.handle_mouse(drag_outside, state_down)
    assert state_outside.mouse_drag_auto_scroll != nil

    # Mouse Up
    up_event = %Mouse{kind: "up", button: "left", x: 50, y: 13}
    {state_up, []} = MouseHandler.handle_mouse(up_event, state_outside)
    assert state_up.mouse_drag_auto_scroll == nil
    assert state_up.notification != nil
  end

  test "mouse scroll over servers list selects prev/next server with bounded clamping", %{
    state: state
  } do
    # Box 1 is at y=0..7 (inner y=1..6)
    # 1. scroll_down on Box 1 moves from server-1 to server-2
    scroll_down_event = %Mouse{kind: "scroll_down", x: 10, y: 3}
    {state_after_down, []} = MouseHandler.handle_mouse(scroll_down_event, state)
    assert state_after_down.active_panel == :sidebar
    assert state_after_down.sidebar_focus == :servers
    assert state_after_down.selected_profile_id == "server-2"

    # 2. scroll_down again at the end of servers list stays on server-2 (does not wrap around)
    {state_still_at_end, []} = MouseHandler.handle_mouse(scroll_down_event, state_after_down)
    assert state_still_at_end.selected_profile_id == "server-2"

    # 3. scroll_up moves back to server-1
    scroll_up_event = %Mouse{kind: "scroll_up", x: 10, y: 3}
    {state_after_up, []} = MouseHandler.handle_mouse(scroll_up_event, state_after_down)
    assert state_after_up.selected_profile_id == "server-1"

    # 4. scroll_up at the top of servers list stays on server-1 (does not wrap around)
    {state_still_at_top, []} = MouseHandler.handle_mouse(scroll_up_event, state_after_up)
    assert state_still_at_top.selected_profile_id == "server-1"
  end

  test "mouse scroll over containers list selects prev/next container with bounded clamping", %{
    state: state
  } do
    # Box 2 is at y=8..15 (inner y=9..14). "container-1" is initially selected.
    # 1. scroll_down moves to "container-2"
    scroll_down_event = %Mouse{kind: "scroll_down", x: 10, y: 10}
    {state_after_down, []} = MouseHandler.handle_mouse(scroll_down_event, state)
    assert state_after_down.active_panel == :sidebar
    assert state_after_down.sidebar_focus == :containers
    assert state_after_down.selected_container_id == "container-2"
    assert state_after_down.selected_container_name == "db"

    # 2. scroll_down at end of containers stays on "container-2" (does not wrap around)
    {state_still_at_end, []} = MouseHandler.handle_mouse(scroll_down_event, state_after_down)
    assert state_still_at_end.selected_container_id == "container-2"

    # 3. scroll_up moves back to "container-1"
    scroll_up_event = %Mouse{kind: "scroll_up", x: 10, y: 10}
    {state_after_up, []} = MouseHandler.handle_mouse(scroll_up_event, state_after_down)
    assert state_after_up.selected_container_id == "container-1"
    assert state_after_up.selected_container_name == "app"

    # 4. scroll_up at top stays on "container-1"
    {state_still_at_top, []} = MouseHandler.handle_mouse(scroll_up_event, state_after_up)
    assert state_still_at_top.selected_container_id == "container-1"
  end

  test "mouse click in scrolled container list accounts for scroll_y", %{state: state} do
    # Create 15 containers
    containers =
      for i <- 1..15 do
        %{id: "c-#{i}", name: "container-#{i}", image: "img", state: "running"}
      end

    multi_container_state = %{
      state
      | containers: %{"server-1" => containers},
        selected_container_id: "c-12",
        selected_container_name: "container-12"
    }

    # Box 2 height is 8 (inner height is 6).
    # With selected c-12 (index 11 of 15), scroll_y = centered_scroll_y(11, 15, 6)
    # 11 - 3 = 8, min(8, 15 - 6 = 9) => scroll_y = 8.
    # Visible rows inside Box 2 (inner y starts at 9):
    # row 0 (y=9) -> index 8 (c-9)
    # row 1 (y=10) -> index 9 (c-10)
    # Click at y=10 (row 1): should select container index 8 + 1 = 9 ("c-10")
    click_event = %Mouse{kind: "down", button: "left", x: 10, y: 10}
    {new_state, []} = MouseHandler.handle_mouse(click_event, multi_container_state)

    assert new_state.selected_container_id == "c-10"
    assert new_state.selected_container_name == "container-10"
  end

  test "same-line char drag selects exact substring and auto-copies on release", %{state: state} do
    # Inner x = 39, prefix_width = 2 -> text col 0 starts at x = 41
    down = %Mouse{kind: "down", button: "left", x: 41, y: 1}
    {s1, []} = MouseHandler.handle_mouse(down, state)
    assert s1.selection_kind == :char
    assert elem(s1.visual_anchor, 1) == 0

    drag = %Mouse{kind: "drag", button: "left", x: 46, y: 1}
    {s2, []} = MouseHandler.handle_mouse(drag, s1)
    assert elem(s2.visual_cursor, 0) == elem(s1.visual_anchor, 0)
    assert elem(s2.visual_cursor, 1) == 5

    up = %Mouse{kind: "up", button: "left", x: 46, y: 1}
    {s3, []} = MouseHandler.handle_mouse(up, s2)
    assert s3.notification == {"Copied 6 chars to clipboard!", 25}
  end

  test "double-click selects smart UUID token and triple-click selects full line", %{state: state} do
    uuid = "550e8400-e29b-41d4-a716-446655440000"
    logs = [%{timestamp: nil, stream: :stdout, message: "req=#{uuid} ok"}]
    s = %{state | logs: logs, logs_scroll_y: 0}

    # Text starts at x=41: "req=" is 4 chars (x=41..44), UUID starts at x=45
    click = %Mouse{kind: "down", button: "left", x: 50, y: 1}
    {s1, []} = MouseHandler.handle_mouse(click, s)
    {s2, []} = MouseHandler.handle_mouse(click, s1)
    assert s2.selection_kind == :char
    assert s2.visual_anchor == {0, 4}
    assert s2.visual_cursor == {0, 4 + String.length(uuid) - 1}
    assert s2.notification == {"Copied #{String.length(uuid)} chars to clipboard!", 25}

    {s3, []} = MouseHandler.handle_mouse(click, s2)
    assert s3.selection_kind == :line
    assert s3.visual_anchor == 0
    assert s3.visual_cursor == 0
    assert s3.notification == {"Copied 1 log line to clipboard!", 25}
  end

  test "stale mouse_drag_tick with mismatched generation is ignored", %{state: state} do
    logs = for i <- 0..49, do: %{timestamp: nil, stream: :stdout, message: "Line #{i}"}
    long_state = %{state | logs: logs, height: 15, width: 100, logs_scroll_y: 0}

    {s_down, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "down", button: "left", x: 50, y: 1}, long_state)

    {s_drag, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "drag", button: "left", x: 50, y: 13}, s_down)

    stale_gen = s_drag.mouse_drag_gen - 1

    {s_stale, []} = MouseHandler.handle_drag_tick(s_drag, stale_gen)
    assert s_stale.logs_scroll_y == s_drag.logs_scroll_y
  end

  test "interactive scrollbar supports thumb drag, track jump, and error mark jump", %{
    state: state
  } do
    logs =
      for i <- 0..199 do
        msg = if i == 150, do: "ERROR database connection failed", else: "INFO ok #{i}"
        %{timestamp: nil, stream: :stdout, message: msg}
      end

    # width=100, logs_area x=38..99, inner x=39..98 -> scrollbar at x=98, inner y=1..26 (height=26)
    sb_state = %{state | logs: logs, logs_scroll_y: 0}

    # 1. Grab thumb at top (x=98, y=1) and drag down to y=20
    {s_grab, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "down", button: "left", x: 98, y: 1}, sb_state)

    assert s_grab.scrollbar_dragging == true
    assert MouseHandler.pointer_shape_at(%Mouse{kind: "moved", x: 98, y: 5}, s_grab) == :grabbing

    {s_drag, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "drag", button: "left", x: 98, y: 20}, s_grab)

    assert s_drag.logs_scroll_y > 0

    {s_up, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "up", button: "left", x: 98, y: 20}, s_drag)

    assert s_up.scrollbar_dragging == false

    # 2. Click on error mark row (idx 150 / 200 * 26 ~= row 19 -> y = 1 + 19 = 20)
    {s_mark, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "down", button: "left", x: 98, y: 20}, sb_state)

    assert is_integer(s_mark.logs_scroll_y)
    assert s_mark.logs_scroll_y in 145..155
  end

  test "horizontal scroll pans logs_scroll_x only in No-Wrap mode and clamps to visible line width",
       %{
         state: state
       } do
    wide_logs = [%{timestamp: nil, stream: :stdout, message: String.duplicate("a", 70)}]
    wrap_state = Map.merge(state, %{logs: wide_logs, logs_wrap: true, logs_scroll_x: 0})
    shift_down = %Mouse{kind: "scroll_down", x: 50, y: 5, modifiers: ["shift"]}
    {same_state, []} = MouseHandler.handle_mouse(shift_down, wrap_state)
    assert Map.get(same_state, :logs_scroll_x, 0) == 0

    # width=100 -> logs_area=62 -> inner=60 -> prefix=2 -> wrap_width=58 -> max_scroll_x = 70 - 58 = 12
    nowrap_state = Map.merge(state, %{logs: wide_logs, logs_wrap: false, logs_scroll_x: 0})
    {panned_r, []} = MouseHandler.handle_mouse(shift_down, nowrap_state)
    assert panned_r.logs_scroll_x == 4

    {panned_r2, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "scroll_right", x: 50, y: 5}, panned_r)

    assert panned_r2.logs_scroll_x == 8

    # Scrolling past max_scroll_x clamps at 12 instead of panning into blank space
    {panned_r3, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "scroll_right", x: 50, y: 5}, panned_r2)

    assert panned_r3.logs_scroll_x == 12

    {panned_r4, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "scroll_right", x: 50, y: 5}, panned_r3)

    assert panned_r4.logs_scroll_x == 12

    {panned_l, []} =
      MouseHandler.handle_mouse(%Mouse{kind: "scroll_left", x: 50, y: 5}, panned_r4)

    assert panned_l.logs_scroll_x == 8
  end

  test "mouse scroll_up keeps :bottom when all logs fit in viewport (prevents accidental pin)", %{
    state: state
  } do
    # state has 5 logs, height 30 -> all fit (max_scroll == 0)
    assert state.logs_scroll_y == :bottom
    {after_scroll, []} = MouseHandler.handle_mouse(%Mouse{kind: "scroll_up", x: 50, y: 5}, state)
    assert after_scroll.logs_scroll_y == :bottom
  end

  test "pointer_shape_at returns :text, :pointer, :grab, and :default appropriately", %{
    state: state
  } do
    logs = for i <- 0..99, do: %{timestamp: nil, stream: :stdout, message: "INFO #{i}"}
    s = %{state | logs: logs, logs_scroll_y: 0}

    assert MouseHandler.pointer_shape_at(%Mouse{kind: "moved", x: 50, y: 10}, s) == :text
    assert MouseHandler.pointer_shape_at(%Mouse{kind: "moved", x: 10, y: 2}, s) == :pointer
    assert MouseHandler.pointer_shape_at(%Mouse{kind: "moved", x: 5, y: 29}, s) == :pointer
    assert MouseHandler.pointer_shape_at(%Mouse{kind: "moved", x: 98, y: 1}, s) == :grab
    assert MouseHandler.pointer_shape_at(%Mouse{kind: "moved", x: 98, y: 25}, s) == :pointer
  end
end
