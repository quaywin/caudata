defmodule Caudata.UI.Components.SidebarTest do
  use ExUnit.Case, async: true

  alias Caudata.UI.Components.Sidebar
  alias ExRatatui.Layout.Rect

  setup do
    profile = %Caudata.Profile{
      id: "test-server",
      host_pattern: "test-server",
      disabled_containers: []
    }

    state = %{
      profiles: [profile],
      selected_profile_id: "test-server",
      selected_container_id: nil,
      sidebar_focus: :servers,
      containers: %{},
      statuses: %{},
      metrics: %{}
    }

    {:ok, state: state}
  end

  test "renders all 4 components when height is large (>= 18)", %{state: state} do
    sidebar_area = %Rect{x: 0, y: 0, width: 38, height: 20}
    widgets = Sidebar.render(state, sidebar_area)

    assert length(widgets) == 4
    # Check that widgets have correct area layouts
    assert Enum.all?(widgets, fn {_, area} -> area.width == 38 end)

    # Verify fixed height 6 for ContainerInfo (box 3) and ServerMetrics (box 4)
    [{_, _area1}, {_, _area2}, {_, area3}, {_, area4}] = widgets
    assert area3.height == 6
    assert area4.height == 6
  end

  test "renders only 2 components (ServerList & ContainerList) when height is small (< 18)", %{
    state: state
  } do
    sidebar_area = %Rect{x: 0, y: 0, width: 38, height: 14}
    widgets = Sidebar.render(state, sidebar_area)

    assert length(widgets) == 2
    # Verify that the two returned widgets are for ServerList and ContainerList
    # which is indicated by their respective box areas totaling the overall height.
    [{_, area1}, {_, area2}] = widgets
    assert area1.width == 38
    assert area2.width == 38
    assert area1.height + area2.height == 14
  end

  test "server list scrolls when active server index exceeds inner height", %{state: state} do
    # Create 10 profiles
    profiles =
      Enum.map(1..10, fn i ->
        %Caudata.Profile{
          id: "server-#{i}",
          host_pattern: "server-#{i}",
          disabled_containers: []
        }
      end)

    # Select the 6th profile (index 5)
    state = %{state | profiles: profiles, selected_profile_id: "server-6"}

    # Box area height is 6, inner height is 6 - 2 = 4.
    # Selected index is 5.
    # div(4, 2) = 2.
    # Expected scroll = max(0, min(5 - 2, 10 - 4)) = 3.
    sidebar_area = %Rect{x: 0, y: 0, width: 38, height: 10}

    widgets = Sidebar.render(state, sidebar_area)
    assert [{server_widget, _} | _] = widgets
    assert server_widget.scroll == {3, 0}
  end

  test "container list scrolls when active container index exceeds inner height", %{state: state} do
    # Setup profiles
    profile = %Caudata.Profile{
      id: "test-server",
      host_pattern: "test-server",
      disabled_containers: []
    }

    # Create 10 containers
    containers =
      Enum.map(1..10, fn i ->
        %{id: "container-#{i}", name: "container-#{i}", image: "ubuntu"}
      end)

    # Select the 6th container (index 5)
    state = %{
      state
      | profiles: [profile],
        selected_profile_id: "test-server",
        selected_container_id: "container-6",
        containers: %{"test-server" => containers}
    }

    # Box area height for containers:
    # sidebar_area height = 10, h < 18.
    # servers_h = 5. box2_area height = 10 - 5 = 5.
    # inner height = 5 - 2 = 3.
    # Selected index is 5.
    # Expected scroll = max(0, min(5 - 1, 10 - 3)) = 4.
    sidebar_area = %Rect{x: 0, y: 0, width: 38, height: 10}

    widgets = Sidebar.render(state, sidebar_area)

    {container_widget, _} =
      Enum.find(widgets, fn {%ExRatatui.Widgets.Paragraph{block: block}, _} ->
        String.contains?(to_string(block.title), "Containers")
      end)

    assert container_widget.scroll == {4, 0}
  end

  test "ServerList border color and title update based on active_panel and focus", %{state: state} do
    box_area = %Rect{x: 0, y: 0, width: 38, height: 10}

    # active_panel: :sidebar, focus: :servers -> cyan border, [ACTIVE] title
    state1 = Map.merge(state, %{active_panel: :sidebar, sidebar_focus: :servers})
    {widget1, _} = Caudata.UI.Components.Sidebar.ServerList.render(state1, box_area)
    assert widget1.block.border_style.fg == :cyan
    assert widget1.block.title == " [1] Servers [ACTIVE] "

    # active_panel: :sidebar, focus: :containers -> dark_gray border, non-[ACTIVE] title
    state2 = Map.merge(state, %{active_panel: :sidebar, sidebar_focus: :containers})
    {widget2, _} = Caudata.UI.Components.Sidebar.ServerList.render(state2, box_area)
    assert widget2.block.border_style.fg == :dark_gray
    assert widget2.block.title == " [1] Servers "

    # active_panel: :main -> dark_gray border, non-[ACTIVE] title
    state3 = Map.merge(state, %{active_panel: :main, sidebar_focus: :servers})
    {widget3, _} = Caudata.UI.Components.Sidebar.ServerList.render(state3, box_area)
    assert widget3.block.border_style.fg == :dark_gray
    assert widget3.block.title == " [1] Servers "
  end

  test "ContainerInfo renders Status, CPU, RAM, Net without Name and Image", %{state: state} do
    box_area = %Rect{x: 0, y: 0, width: 38, height: 6}

    container = %{
      id: "container-1",
      name: "app",
      image: "nginx:latest",
      state: "running",
      status: "Up 2 hours",
      cpu_text: "12.5%",
      ram_text: "256MiB / 2GiB"
    }

    state = %{
      state
      | selected_container_id: "container-1",
        containers: %{"test-server" => [container]}
    }

    {widget, _} = Caudata.UI.Components.Sidebar.ContainerInfo.render(state, box_area)

    rendered_text =
      Enum.map_join(widget.text, "\n", fn line ->
        Enum.map_join(line.spans, "", & &1.content)
      end)

    # Status, CPU, RAM, Net must be present
    assert String.contains?(rendered_text, "Status:")
    assert String.contains?(rendered_text, "Up 2 hours")
    assert String.contains?(rendered_text, "CPU:")
    assert String.contains?(rendered_text, "12.5%")
    assert String.contains?(rendered_text, "RAM:")
    assert String.contains?(rendered_text, "256MiB / 2GiB")
    assert String.contains?(rendered_text, "Net:")
    assert String.contains?(rendered_text, "--")

    # Name and Image must NOT be present
    refute String.contains?(rendered_text, "Name:")
    refute String.contains?(rendered_text, "Image:")
  end

  test "ContainerInfo renders real-time network speed with arrows when available", %{state: state} do
    box_area = %Rect{x: 0, y: 0, width: 38, height: 6}

    container = %{
      id: "container-1",
      name: "app",
      image: "nginx:latest",
      state: "running",
      status: "Up 2 hours",
      cpu_text: "12.5%",
      ram_text: "256MiB / 2GiB",
      net_rx_speed: 15 * 1024,
      net_tx_speed: 3 * 1024
    }

    state = %{
      state
      | selected_container_id: "container-1",
        containers: %{"test-server" => [container]}
    }

    {widget, _} = Caudata.UI.Components.Sidebar.ContainerInfo.render(state, box_area)

    rendered_text =
      Enum.map_join(widget.text, "\n", fn line ->
        Enum.map_join(line.spans, "", & &1.content)
      end)

    assert String.contains?(rendered_text, "Net:")
    assert String.contains?(rendered_text, "▼")
    assert String.contains?(rendered_text, "15.0 KB/s")
    assert String.contains?(rendered_text, "▲")
    assert String.contains?(rendered_text, "3.0 KB/s")
  end

  test "ServerMetrics renders CPU, RAM, Disk, and Net rows", %{state: state} do
    box_area = %Rect{x: 0, y: 0, width: 38, height: 6}

    metrics = {25, 40, 6.4, 16.0, 50, 50.0, 100, 120 * 1024, 45 * 1024}

    state = %{
      state
      | statuses: %{"test-server" => :connected},
        metrics: %{"test-server" => metrics}
    }

    {widget, _} = Caudata.UI.Components.Sidebar.ServerMetrics.render(state, box_area)

    rendered_text =
      Enum.map_join(widget.text, "\n", fn line ->
        Enum.map_join(line.spans, "", & &1.content)
      end)

    assert String.contains?(rendered_text, "CPU:")
    assert String.contains?(rendered_text, "25%")
    assert String.contains?(rendered_text, "RAM:")
    assert String.contains?(rendered_text, "6.4G / 16.0G")
    assert String.contains?(rendered_text, "Disk:")
    assert String.contains?(rendered_text, "50.0G / 100G")
    assert String.contains?(rendered_text, "Net:")
    assert String.contains?(rendered_text, "120.0 KB/s")
    assert String.contains?(rendered_text, "45.0 KB/s")
  end

  test "ContainerList fits right-aligned RAM within box width and shows total RAM on bottom-right border",
       %{
         state: state
       } do
    box_area = %Rect{x: 0, y: 0, width: 30, height: 6}

    containers = [
      %{
        id: "c1",
        name: "very-long-service-container-name",
        image: "nginx",
        state: "running",
        ram_bytes: 94_371_840
      },
      %{
        id: "c2",
        name: "redis",
        image: "redis",
        state: "running",
        ram_bytes: 209_715_200
      }
    ]

    metrics = {10, 20, 1.0, 8.0, 30, 3.0, 10, 0, 0}

    state = %{
      state
      | selected_container_id: "c1",
        containers: %{"test-server" => containers},
        metrics: %{"test-server" => metrics}
    }

    {widget, _} = Caudata.UI.Components.Sidebar.ContainerList.render(state, box_area)

    assert length(widget.text) == 2

    [row1, row2] =
      Enum.map(widget.text, fn line ->
        Enum.map_join(line.spans, "", & &1.content)
      end)

    assert String.ends_with?(row1, "90MiB")
    assert String.ends_with?(row2, "200MiB")

    assert [
             %ExRatatui.Widgets.Block.Title{
               content: " 290MiB / 8GiB ",
               position: :bottom,
               alignment: :right,
               style: %ExRatatui.Style{fg: :cyan}
             }
           ] = widget.block.titles

    # 2 borders + 2 prefix + 3 cols (emoji + space); inner width is width - 2.
    # String.length counts the emoji as 1 codepoint, so display width is len + 1.
    inner_width = box_area.width - 2
    assert String.length(row1) + 1 <= inner_width
    assert String.length(row2) + 1 <= inner_width
  end

  test "ContainerList total RAM border title does not consume a scrollable content row", %{
    state: state
  } do
    containers4 =
      Enum.map(1..4, fn i ->
        %{
          id: "c-#{i}",
          name: "app-#{i}",
          image: "nginx",
          state: "running",
          ram_bytes: 104_857_600
        }
      end)

    # inner_height = 6 - 2 = 4; 4 containers fit without scrolling or scrollbar.
    box_area = %Rect{x: 0, y: 0, width: 38, height: 6}

    state4 = %{
      state
      | selected_container_id: "c-4",
        containers: %{"test-server" => containers4},
        metrics: %{}
    }

    {widget4, _} = Caudata.UI.Components.Sidebar.ContainerList.render(state4, box_area)
    assert widget4.scroll == {0, 0}
    assert [%{content: " 400MiB ", position: :bottom, alignment: :right}] = widget4.block.titles

    # 5 containers overflow inner_height = 4 by 1 row and keep total RAM pinned.
    containers5 =
      containers4 ++
        [%{id: "c-5", name: "app-5", image: "nginx", state: "running", ram_bytes: 104_857_600}]

    state5 = %{state4 | selected_container_id: "c-5", containers: %{"test-server" => containers5}}

    assert [{widget5, _}, {scrollbar, _}] =
             Caudata.UI.Components.Sidebar.ContainerList.render(state5, box_area)

    assert widget5.scroll == {1, 0}
    assert scrollbar.content_length == 1
    assert scrollbar.position == 1
    assert [%{content: " 500MiB ", position: :bottom, alignment: :right}] = widget5.block.titles
  end

  test "ContainerList displays Connecting when empty and server is connecting", %{state: state} do
    box_area = %Rect{x: 0, y: 0, width: 38, height: 6}

    connecting_state = %{state | statuses: %{"test-server" => :connecting}}
    {widget, _} = Caudata.UI.Components.Sidebar.ContainerList.render(connecting_state, box_area)

    text =
      Enum.map_join(widget.text, "\n", fn line -> Enum.map_join(line.spans, "", & &1.content) end)

    assert String.contains?(text, "(Connecting...)")

    disconnected_state = %{state | statuses: %{"test-server" => :disconnected}}

    {widget2, _} =
      Caudata.UI.Components.Sidebar.ContainerList.render(disconnected_state, box_area)

    text2 =
      Enum.map_join(widget2.text, "\n", fn line -> Enum.map_join(line.spans, "", & &1.content) end)

    assert String.contains?(text2, "(Disconnected)")
  end
end
