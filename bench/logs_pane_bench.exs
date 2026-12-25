# Micro-benchmark suite for LogsPane scrolling, layout, filtering, and mouse bursts
# Run with: rtk mix run bench/logs_pane_bench.exs

alias Caudata.UI.Components.LogsPane
alias Caudata.UI.Components.LogsPane.EventHandler
alias Caudata.UI.Components.LogsPane.MouseHandler
alias Caudata.UI.ViewHelper
alias ExRatatui.Event.Mouse
alias ExRatatui.Layout.Rect

IO.puts("=================================================================")
IO.puts(" Caudata LogsPane Performance Benchmark (10,000 lines)")
IO.puts("=================================================================\n")

sample_json =
  ~s({"time":"2026-08-04T13:14:00Z","level":"info","ip":"192.168.1.10","method":"GET","url":"/api/v1/users/profile/settings/notifications","status":200,"req_id":"550e8400-e29b-41d4-a716-446655440000","duration_ms":45,"msg":"Processed incoming request with extended metadata payload for benchmarking wrap"})

sample_error =
  ~s({"time":"2026-08-04T13:14:01Z","level":"error","service":"api","msg":"Connection timeout to 10.0.0.42:5432 after 5000ms while executing query SELECT * FROM sessions WHERE token='abc-def-123'"})

logs_10k =
  for i <- 0..9_999 do
    cond do
      rem(i, 50) == 0 ->
        %{seq: i, timestamp: "2026-08-04T13:14:01Z", stream: :stderr, message: "[#{i}] #{sample_error}"}

      rem(i, 3) == 0 ->
        %{seq: i, timestamp: "2026-08-04T13:14:00Z", stream: :stdout, message: "[#{i}] #{sample_json}"}

      true ->
        %{
          seq: i,
          timestamp: "2026-08-04T13:14:00Z",
          stream: :stdout,
          message: "[#{i}] INFO 192.168.1.#{rem(i, 255)} GET /api/v1/health HTTP/1.1 200 12ms req_id=550e8400-e29b-41d4-a716-446655440000"
        }
    end
  end

profile = %Caudata.Profile{id: "bench-server", host_pattern: "bench-server", disabled_containers: []}

base_state = %{
  profiles: [profile],
  selected_profile_id: "bench-server",
  selected_container_id: "c1",
  selected_container_name: "api",
  active_panel: :logs,
  logs_full_screen: false,
  mode: :browsing,
  logs: logs_10k,
  logs_first_seq: 0,
  logs_last_seq: 9_999,
  logs_stream_gen: 1,
  logs_count: 10_000,
  logs_scroll_y: 4_000,
  logs_scroll_x: 0,
  logs_wrap: true,
  logs_fetch_limit: 10_000,
  loading_history: false,
  containers: %{"bench-server" => [%{id: "c1", name: "api", image: "app", state: "running"}]},
  show_timestamps: false,
  filter_regex: "",
  filter_error: false,
  log_level_filter: :all,
  freeze: false,
  visual_anchor: nil,
  visual_cursor: nil,
  modal_visible: false,
  modal_type: nil,
  width: 120,
  height: 40
}

filtered_state = %{base_state | filter_regex: "192\\.168\\.1\\.1", logs_scroll_y: 500}
visual_state = %{base_state | mode: :selecting, visual_cursor: 5_000, visual_anchor: 4_990, logs_scroll_y: 5_000}
logs_area = %Rect{x: 38, y: 0, width: 82, height: 38}
wrap_width = ViewHelper.get_logs_inner_width(base_state)
filtered_logs = ViewHelper.get_displayed_logs(filtered_state)
filtered_tag = ViewHelper.wrap_cache_tag(filtered_state)

# Warm caches once to measure steady-state redraw/scroll cost
_ = LogsPane.render(base_state, logs_area)
_ = LogsPane.render(filtered_state, logs_area)

Benchee.run(
  %{
    "1. count_wrapped_lines (10k, unfiltered)" => fn ->
      ViewHelper.count_wrapped_lines(logs_10k, wrap_width, 10_000, ViewHelper.wrap_cache_tag(base_state))
    end,
    "2. count_wrapped_lines (filtered)" => fn ->
      ViewHelper.count_wrapped_lines(filtered_logs, wrap_width, length(filtered_logs), filtered_tag)
    end,
    "3. find_wrapped_line_offset (filtered, mid)" => fn ->
      ViewHelper.find_wrapped_line_offset(filtered_logs, 1_500, wrap_width, length(filtered_logs), filtered_tag)
    end,
    "4. LogsPane.render (10k, scrolled)" => fn ->
      LogsPane.render(%{base_state | logs_scroll_y: 4_000 + :rand.uniform(20)}, logs_area)
    end,
    "5. LogsPane.render (filtered, scrolled)" => fn ->
      LogsPane.render(%{filtered_state | logs_scroll_y: 300 + :rand.uniform(20)}, logs_area)
    end,
    "6. visual mode 'j' keypress (line 5000)" => fn ->
      EventHandler.handle_key(:char, %{key: :char, char: "j"}, visual_state)
    end,
    "7. burst 30x mouse scroll_up (handler only)" => fn ->
      Enum.reduce(1..30, base_state, fn _, st ->
        {next, _} = MouseHandler.handle_mouse(%Mouse{kind: "scroll_up", x: 60, y: 15}, st)
        next
      end)
    end
  },
  time: 2,
  warmup: 0.5,
  memory_time: 0.5
)
