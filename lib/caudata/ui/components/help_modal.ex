defmodule Caudata.UI.Components.HelpModal do
  @moduledoc """
  Renders a popup modal displaying all available keyboard shortcuts categorized by section.
  """
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Popup

  @sections [
    {"🌐 Global Shortcuts",
     [
       {"1 / 2 / 3", "Jump focus to Servers (1), Containers (2), or Logs (3)"},
       {"Tab  or  ← / →", "Cycle active panel focus (1 ↔ 2 ↔ 3)"},
       {"l / L", "Open Log Level filter modal (hl standard)"},
       {"a / A", "Open Add Server connection modal"},
       {"s / S", "Open Global Settings modal"},
       {"f / F", "Toggle Fullscreen Logs view"},
       {"t / T", "Toggle log timestamps"},
       {"w / W", "Toggle Wrap / No-Wrap mode (Shift/Alt+wheel pans horizontally)"},
       {"? ", "Toggle this Help modal"},
       {"q / Ctrl+C", "Quit Caudata"}
     ]},
    {"📁 Servers (Panel 1)",
     [
       {"j / k  or  ↑ / ↓", "Navigate server list"},
       {"Enter", "Connect / Refresh server"}
     ]},
    {"📦 Containers & Services (Panel 2)",
     [
       {"j / k  or  ↑ / ↓", "Navigate container / service list"},
       {"Enter / m", "Open Docker container actions (Start/Stop/Restart/Kill/Inspect)"},
       {"Space", "Toggle log stream on/off"}
     ]},
    {"📜 Logs Pane (Panel 3)",
     [
       {"j / k  or  ↑ / ↓", "Scroll logs down / up (with auto-acceleration)"},
       {"g / G", "Jump to Top (g) or Bottom (G) of logs"},
       {"PageUp / PageDown", "Scroll logs page-by-page"},
       {"l / L", "Open Log Level filter modal (hl standard)"},
       {"/", "Enter Live Regex Filter search mode"},
       {"n / N", "Jump to next / previous search match"},
       {"e / E", "Jump to next / previous error log line"},
       {"Enter", "Open pretty-printed JSON / log detail popup"},
       {"v / V", "Enter Visual Selection mode (extend selection with j/k)"},
       {"Mouse Drag / 2x / 3x",
        "Select chars, smart token (UUID/IP/URL), or full line & auto-copy"},
       {"Scrollbar", "Drag thumb to scrub, click error/warn/search mark to jump"},
       {"y / Y", "Copy all displayed logs (or selected lines) to clipboard"},
       {"Esc", "Clear active filter regex / exit visual mode"}
     ]},
    {"✏️ Form & Modal Shortcuts",
     [
       {"Tab / Shift+Tab", "Navigate next / previous form field"},
       {"Enter", "Submit form / Confirm modal action"},
       {"1 - 6", "Quick-select action number in container action modal"},
       {"y / n", "Confirm (y) or Cancel (n) destructive confirmation dialogs"},
       {"Esc / q", "Close active modal"}
     ]}
  ]

  @doc """
  Renders the help modal popup widget.
  """
  def render(state) do
    scroll_y = Map.get(state, :help_modal_scroll_y, 0)

    lines =
      Enum.flat_map(@sections, fn {header, shortcuts} ->
        header_line = Line.new([Span.new(header, style: %Style{fg: :cyan, modifiers: [:bold]})])

        shortcut_lines =
          Enum.map(shortcuts, fn {keys, desc} ->
            pad_keys = String.pad_trailing(keys, 22)

            Line.new([
              Span.new("  " <> pad_keys, style: %Style{fg: :yellow, modifiers: [:bold]}),
              Span.new(desc, style: %Style{fg: :white})
            ])
          end)

        [header_line | shortcut_lines] ++ [Line.new([])]
      end)

    popup_inner_width = max(10, div(Map.get(state, :width, 80) * 80, 100) - 4)

    header_bar = [
      Line.new([
        Span.new(" Caudata Keyboard Reference — Lazygit-Style Navigation",
          style: %Style{fg: :green, modifiers: [:bold]}
        )
      ]),
      Line.new([
        Span.new(String.duplicate("─", popup_inner_width), style: %Style{fg: :dark_gray})
      ]),
      Line.new([])
    ]

    footer_bar = [
      Line.new([
        Span.new(" Press ", style: %Style{fg: :dark_gray}),
        Span.new("[Esc]", style: %Style{fg: :red, modifiers: [:bold]}),
        Span.new(" or ", style: %Style{fg: :dark_gray}),
        Span.new("[q]", style: %Style{fg: :red, modifiers: [:bold]}),
        Span.new(" or ", style: %Style{fg: :dark_gray}),
        Span.new("[?]", style: %Style{fg: :yellow, modifiers: [:bold]}),
        Span.new(" to close help menu ", style: %Style{fg: :dark_gray})
      ])
    ]

    total_content_lines = header_bar ++ lines ++ footer_bar

    popup_widget = %Popup{
      content: %Paragraph{
        text: total_content_lines,
        scroll: {scroll_y, 0}
      },
      block: %Block{
        title: " ❓ Keybinding Help Reference ",
        borders: [:all],
        border_type: :rounded
      },
      percent_width: 80,
      percent_height: 80
    }

    [popup_widget]
  end

  @total_lines 3 +
                 Enum.reduce(@sections, 0, fn {_h, list}, acc -> acc + 1 + length(list) + 1 end) +
                 1

  def total_lines, do: @total_lines

  @doc """
  Handles key events when the help modal is active.
  """
  def handle_key(key, key_data, model) do
    norm_key = if key == :char, do: Map.get(key_data, :char), else: key
    scroll_y = Map.get(model, :help_modal_scroll_y, 0)
    inner_height = max(1, div(Map.get(model, :height, 24) * 80, 100) - 4)
    max_scroll = max(0, total_lines() - inner_height)

    case norm_key do
      k when k in [:escape, :esc, "q", "Q", "?"] ->
        {%{model | modal_visible: false, modal_type: :select_ssh}, []}

      k when k in [:down, "j", "J"] ->
        new_scroll = min(max_scroll, scroll_y + 1)
        {%{model | help_modal_scroll_y: new_scroll}, []}

      k when k in [:up, "k", "K"] ->
        new_scroll = max(0, scroll_y - 1)
        {%{model | help_modal_scroll_y: new_scroll}, []}

      k when k in [:page_down, :pagedown] ->
        new_scroll = min(max_scroll, scroll_y + inner_height)
        {%{model | help_modal_scroll_y: new_scroll}, []}

      k when k in [:page_up, :pageup] ->
        new_scroll = max(0, scroll_y - inner_height)
        {%{model | help_modal_scroll_y: new_scroll}, []}

      k when k in [:home, "g"] ->
        {%{model | help_modal_scroll_y: 0}, []}

      k when k in [:end, "G"] ->
        {%{model | help_modal_scroll_y: max_scroll}, []}

      _ ->
        {model, []}
    end
  end
end
