defmodule Caudata.UI.Components.Sidebar.ContainerList do
  @moduledoc """
  Renders the Box 2: Containers List component of the sidebar.
  """
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Block.Title
  alias ExRatatui.Widgets.Paragraph
  alias Caudata.UI.ViewHelper

  def render(state, box_area, precomputed_containers \\ nil) do
    focus = Map.get(state, :sidebar_focus, :servers)
    selected_profile = Enum.find(state.profiles, &(&1.id == state.selected_profile_id))

    enabled_containers =
      cond do
        precomputed_containers != nil ->
          precomputed_containers

        selected_profile ->
          Caudata.UI.ViewHelper.get_enabled_containers(
            selected_profile,
            Map.get(state.containers, selected_profile.id, [])
          )

        true ->
          []
      end

    container_rows =
      cond do
        is_nil(selected_profile) ->
          [Line.new([Span.new("  No server selected")])]

        enabled_containers == [] ->
          status = Map.get(state.statuses, selected_profile.id, :disconnected)

          case status do
            :connected -> [Line.new([Span.new("  No containers found")])]
            :connecting -> [Line.new([Span.new("  (Connecting...)"), Span.new("       ")])]
            _ -> [Line.new([Span.new("  (Disconnected)"), Span.new("       ")])]
          end

        true ->
          # Reserve borders (2) + selection prefix (2) + icon (up to 3 cols for
          # 2-cell emoji + space) so the live RAM reading stays inside the box.
          row_width = max(0, box_area.width - 7)

          Enum.map(enabled_containers, fn container ->
              is_selected = to_string(state.selected_container_id) == to_string(container.id)
              prefix = if is_selected, do: "> ", else: "  "

              is_file = ViewHelper.file_container?(container)
              is_service = ViewHelper.service_container?(container)

              container_image = Map.get(container, :image)

              is_launchd =
                container_image == "launchd" or
                  String.starts_with?(to_string(container.id), "launchd:")

              is_running =
                Map.get(container, :state) == "running" or is_file or is_service

              {icon, icon_color} =
                cond do
                  is_file -> {"📄 ", :yellow}
                  is_launchd -> {"⚙ ", :light_blue}
                  is_service -> {"⚙ ", :magenta}
                  is_running -> {"🐳 ", :cyan}
                  true -> {"🔴 ", :red}
                end

              fg_color =
                cond do
                  is_selected && focus == :containers -> :green
                  is_selected -> :white
                  not is_running -> :dark_gray
                  true -> :white
                end

              style = %Style{
                fg: fg_color,
                modifiers: if(is_selected, do: [:bold], else: [])
              }

              ram_bytes = Map.get(container, :ram_bytes)
              ram_text = if is_integer(ram_bytes), do: ViewHelper.format_bytes(ram_bytes)

              {name_text, ram_span} =
                if ram_text do
                  ram_len = String.length(ram_text)
                  name_max = max(1, row_width - ram_len - 1)

                  truncated =
                    container.name
                    |> to_string()
                    |> String.slice(0, name_max)

                  {String.pad_trailing(truncated, name_max + 1),
                   Span.new(ram_text, style: %Style{fg: :dark_gray})}
                else
                  {to_string(container.name), nil}
                end

              spans =
                [
                  Span.new(prefix, style: style),
                  Span.new(icon, style: %Style{fg: icon_color}),
                  Span.new(name_text, style: style)
                ]

              spans = if ram_span, do: spans ++ [ram_span], else: spans

              Line.new(spans)
            end)
      end

    total_ram_titles =
      if selected_profile && enabled_containers != [] do
        build_total_ram_titles(enabled_containers, state, selected_profile)
      else
        []
      end

    active_panel = Map.get(state, :active_panel, :sidebar)

    border_color =
      if active_panel == :sidebar and focus == :containers do
        :cyan
      else
        :dark_gray
      end

    selected_idx =
      Enum.find_index(
        enabled_containers,
        &(to_string(&1.id) == to_string(state.selected_container_id))
      )

    n = if enabled_containers == [], do: 0, else: length(container_rows)
    inner_height = max(0, box_area.height - 2)

    scroll_y = ViewHelper.centered_scroll_y(selected_idx, n, inner_height)

    widget = %Paragraph{
      text: container_rows,
      scroll: {scroll_y, 0},
      block: %Block{
        title:
          if(active_panel == :sidebar and focus == :containers,
            do: " [2] Containers / Services [ACTIVE] ",
            else: " [2] Containers / Services "
          ),
        titles: total_ram_titles,
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: border_color}
      }
    }

    if n > inner_height do
      max_scroll = max(1, n - inner_height)

      scrollbar_widget = %ExRatatui.Widgets.Scrollbar{
        orientation: :vertical_right,
        content_length: max_scroll,
        position: min(scroll_y, max_scroll),
        thumb_style: %Style{fg: :cyan},
        track_style: %Style{fg: :dark_gray}
      }

      [{widget, box_area}, {scrollbar_widget, box_area}]
    else
      {widget, box_area}
    end
  end

  # Bottom-right border title summing the live working-set RAM of all running
  # containers, compared against the host total when server metrics are available.
  defp build_total_ram_titles(containers, state, selected_profile) do
    running_ram =
      containers
      |> Enum.filter(&(Map.get(&1, :state) == "running" and is_integer(Map.get(&1, :ram_bytes))))
      |> Enum.map(&Map.get(&1, :ram_bytes))

    case running_ram do
      [] ->
        []

      ram_list ->
        total = Enum.sum(ram_list)
        host_total = host_total_bytes(state, selected_profile)

        text =
          if is_integer(host_total) and host_total > 0 do
            " #{ViewHelper.format_bytes(total)} / #{ViewHelper.format_bytes(host_total)} "
          else
            " #{ViewHelper.format_bytes(total)} "
          end

        [
          %Title{
            content: text,
            position: :bottom,
            alignment: :right,
            style: %Style{fg: :cyan}
          }
        ]
    end
  end

  defp host_total_bytes(_state, nil), do: nil

  defp host_total_bytes(state, profile) do
    case Map.get(state.metrics, profile.id) do
      {_cpu, _ram_pct, _used_ram, total_ram_gb, _disk_pct, _used_disk, _total_disk, _rx, _tx}
      when is_number(total_ram_gb) ->
        round(total_ram_gb * 1024 * 1024 * 1024)

      _ ->
        nil
    end
  end
end
