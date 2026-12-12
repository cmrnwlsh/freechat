defmodule Freechat.TUI.Renderer do
  @moduledoc """
  Pure widget layout and styling helpers for `Freechat.TUI.ChatApp`, rendering
  `ExRatatui` panes, `Scrollbar`, `SlashCommands` autocomplete, inline markdown
  spans, and `Popup` + `Markdown` modal overlays.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Markdown, Paragraph, Popup, Scrollbar, SlashCommands, TextInput}
  alias ExRatatui.Widgets.List, as: TuiList

  @inline_token_regex ~r/(`[^`\n]+`|\*\*[^*\n]+\*\*|(?:^|[^a-zA-Z0-9_-])@[a-z0-9][a-z0-9_-]{1,23})/i

  @doc """
  Renders the complete TUI frame widget list for `ChatApp`.
  """
  @spec render_frame(map(), ExRatatui.Frame.t(), [SlashCommands.Command.t()]) :: [
          {ExRatatui.widget(), Rect.t()}
        ]
  def render_frame(state, frame, commands) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [header_rect, body_rect] = Layout.split(area, :vertical, [{:length, 3}, {:min, 5}])

    panes = split_body_panes(body_rect, frame.width)
    center_widgets = render_center_pane(state, panes.center)

    base_widgets =
      [
        {render_header(state), header_rect},
        {render_rooms_sidebar(state), panes.rooms}
      ] ++ center_widgets

    with_users =
      if panes.users do
        base_widgets ++ [{render_users_sidebar(state), panes.users}]
      else
        base_widgets
      end

    with_autocomplete = maybe_render_autocomplete(with_users, state, panes.center, commands)
    maybe_render_popup(with_autocomplete, state, area)
  end

  @doc """
  Matches registered slash commands for the current composer input when autocomplete is active.
  """
  @spec matching_commands(map(), [SlashCommands.Command.t()]) :: [SlashCommands.Command.t()]
  def matching_commands(state, commands) do
    trimmed = String.trim_leading(state.input_value || "")

    if state.focus == :composer and is_nil(state.popup) and not state.autocomplete_dismissed and
         String.starts_with?(trimmed, "/") and not String.contains?(trimmed, " ") do
      case SlashCommands.parse(trimmed) do
        {:command, prefix} -> SlashCommands.match_commands(commands, prefix)
        :no_command -> []
      end
    else
      []
    end
  end

  defp split_body_panes(body_rect, width) when width >= 80 do
    [rooms, center, users] =
      Layout.split(body_rect, :horizontal, [{:length, 26}, {:fill, 1}, {:length, 24}])

    %{rooms: rooms, center: center, users: users}
  end

  defp split_body_panes(body_rect, _width) do
    [rooms, center] = Layout.split(body_rect, :horizontal, [{:length, 22}, {:fill, 1}])
    %{rooms: rooms, center: center, users: nil}
  end

  defp render_header(state) do
    active_label = current_room_label(state)
    topic = (state.active_room && state.active_room.topic) || "no topic"

    line =
      Line.new([
        Span.new(" Freechat ", style: %Style{fg: :black, bg: :cyan, modifiers: [:bold]}),
        Span.new(" @#{state.user.username} ", style: %Style{fg: :green, modifiers: [:bold]}),
        Span.new("· #{active_label} ", style: %Style{fg: :white, modifiers: [:bold]}),
        Span.new("(#{topic}) ", style: %Style{fg: :dark_gray}),
        Span.new("· node:#{node()} ", style: %Style{fg: :yellow}),
        Span.new("· Tab:pane F1:help Ctrl+Q:quit", style: %Style{fg: :dark_gray})
      ])

    %Paragraph{
      text: [line],
      block: %Block{
        title: "Freechat SSH TUI",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      }
    }
  end

  defp render_rooms_sidebar(state) do
    items =
      Enum.map(state.rooms, fn room ->
        marker = if room.unread?, do: "● ", else: "  "
        prefix = if room.kind == :private, do: "🔒 ", else: ""

        mention_tag =
          if Map.get(room, :mention_count, 0) > 0, do: " @#{room.mention_count}", else: ""

        active? = room.id == state.active_room_id

        style =
          cond do
            active? -> %Style{fg: :cyan, modifiers: [:bold]}
            room.unread? -> %Style{fg: :yellow, modifiers: [:bold]}
            true -> %Style{fg: :gray}
          end

        Line.new([Span.new("#{marker}#{prefix}#{room.label}#{mention_tag}", style: style)])
      end)

    %TuiList{
      items: items,
      selected: state.selected_room_idx,
      highlight_symbol: "▸ ",
      highlight_style: %Style{fg: :black, bg: :cyan, modifiers: [:bold]},
      block: %Block{
        title: "Rooms [#{length(state.rooms)}]",
        borders: [:all],
        border_type: :rounded,
        border_style: pane_border_style(state.focus == :rooms)
      }
    }
  end

  defp render_center_pane(state, center_rect) do
    status_line = status_banner_text(state)

    if status_line do
      [timeline_rect, notice_rect, composer_rect] =
        Layout.split(center_rect, :vertical, [{:fill, 1}, {:length, 1}, {:length, 3}])

      notice_widget = %Paragraph{
        text: [Line.new([Span.new(" " <> status_line, style: %Style{fg: :yellow})])]
      }

      render_timeline_widgets(state, timeline_rect) ++
        [
          {notice_widget, notice_rect},
          {render_composer(state), composer_rect}
        ]
    else
      [timeline_rect, composer_rect] =
        Layout.split(center_rect, :vertical, [{:fill, 1}, {:length, 3}])

      render_timeline_widgets(state, timeline_rect) ++
        [{render_composer(state), composer_rect}]
    end
  end

  defp render_timeline_widgets(state, rect) do
    lines =
      case state.messages do
        [] ->
          [
            Line.new([
              Span.new("No messages yet. Say hello or type /help!", style: %Style{fg: :dark_gray})
            ])
          ]

        msgs ->
          Enum.map(msgs, &format_message_line(&1, state.user.username))
      end

    inner_width = max(rect.width - 2, 1)
    inner_height = max(rect.height - 2, 1)
    total_rows = Enum.reduce(lines, 0, fn line, acc -> acc + wrapped_rows(line, inner_width) end)
    max_scroll = max(total_rows - inner_height, 0)
    scroll_row = max(max_scroll - state.scroll_back, 0)

    paragraph = %Paragraph{
      text: lines,
      wrap: true,
      scroll: {scroll_row, 0},
      block: %Block{
        title: current_room_label(state),
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :dark_gray}
      }
    }

    if total_rows > inner_height do
      scrollbar = %Scrollbar{
        orientation: :vertical_right,
        content_length: total_rows,
        position: scroll_row,
        viewport_content_length: inner_height,
        thumb_style: %Style{fg: :cyan},
        track_style: %Style{fg: :dark_gray}
      }

      [{paragraph, rect}, {scrollbar, rect}]
    else
      [{paragraph, rect}]
    end
  end

  defp render_composer(state) do
    %TextInput{
      state: state.input,
      placeholder: "Message #{current_room_label(state)} or /help...",
      placeholder_style: %Style{fg: :dark_gray},
      cursor_style: %Style{modifiers: [:reversed]},
      block: %Block{
        title: "Composer",
        borders: [:all],
        border_type: :rounded,
        border_style: pane_border_style(state.focus == :composer)
      }
    }
  end

  defp render_users_sidebar(state) do
    items =
      Enum.map(state.online_users, fn entry ->
        badges = Enum.map_join(entry.transports, ",", &Atom.to_string/1)

        Line.new([
          Span.new("● ", style: %Style{fg: :green}),
          Span.new(entry.username, style: %Style{fg: :white}),
          Span.new(" [#{badges}]", style: %Style{fg: :dark_gray})
        ])
      end)

    %TuiList{
      items: items,
      selected: state.selected_user_idx,
      highlight_symbol: "▸ ",
      highlight_style: %Style{fg: :black, bg: :green, modifiers: [:bold]},
      block: %Block{
        title: "Online [#{length(state.online_users)}]",
        borders: [:all],
        border_type: :rounded,
        border_style: pane_border_style(state.focus == :users)
      }
    }
  end

  defp maybe_render_autocomplete(widgets, state, center_rect, commands) do
    case matching_commands(state, commands) do
      [] ->
        widgets

      matched ->
        selected = min(state.autocomplete_idx, max(length(matched) - 1, 0))

        popup_widgets =
          SlashCommands.render_autocomplete(matched,
            area: center_rect,
            selected: selected,
            percent_width: 72,
            percent_height: 45
          )

        widgets ++ popup_widgets
    end
  end

  defp maybe_render_popup(widgets, %{popup: nil}, _area), do: widgets

  defp maybe_render_popup(widgets, %{popup: %{title: title, markdown: md}}, area) do
    popup = %Popup{
      content: %Markdown{content: md, wrap: true},
      block: %Block{
        title: "#{title} (Esc to close)",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      },
      percent_width: 75,
      percent_height: 70
    }

    widgets ++ [{popup, area}]
  end

  defp format_message_line(message, current_username) do
    ts = Calendar.strftime(message.inserted_at, "%H:%M")
    username = (message.user && message.user.username) || "unknown"
    origin_tag = Atom.to_string(message.origin)
    origin_color = if message.origin == :ssh, do: :green, else: :magenta

    header_spans = [
      Span.new("[#{ts}] ", style: %Style{fg: :dark_gray}),
      Span.new("<#{username}", style: %Style{fg: :cyan, modifiers: [:bold]}),
      Span.new("·#{origin_tag}", style: %Style{fg: origin_color}),
      Span.new("> ", style: %Style{fg: :cyan, modifiers: [:bold]})
    ]

    body_spans = style_inline_body(message.body, current_username)

    tail_spans =
      if message.edited_at do
        [Span.new(" (edited)", style: %Style{fg: :dark_gray})]
      else
        []
      end

    Line.new(header_spans ++ body_spans ++ tail_spans)
  end

  defp style_inline_body(body, current_username) do
    @inline_token_regex
    |> Regex.split(body, include_captures: true, trim: true)
    |> Enum.flat_map(&style_inline_segment(&1, current_username))
  end

  defp style_inline_segment("`" <> _ = seg, _current_username) do
    code = String.trim(seg, "`")
    [Span.new(code, style: %Style{fg: :green})]
  end

  defp style_inline_segment("**" <> _ = seg, _current_username) do
    inner = seg |> String.trim_leading("**") |> String.trim_trailing("**")
    [Span.new(inner, style: %Style{fg: :white, modifiers: [:bold]})]
  end

  defp style_inline_segment(seg, current_username) do
    case Regex.run(~r/^(.*)(@[a-z0-9][a-z0-9_-]{1,23})$/i, seg) do
      [_, prefix, mention] ->
        mention_color =
          if String.downcase(String.trim_leading(mention, "@")) == current_username,
            do: :yellow,
            else: :cyan

        prefix_span =
          if prefix != "", do: [Span.new(prefix, style: %Style{fg: :white})], else: []

        prefix_span ++ [Span.new(mention, style: %Style{fg: mention_color, modifiers: [:bold]})]

      _ ->
        [Span.new(seg, style: %Style{fg: :white})]
    end
  end

  defp status_banner_text(state) do
    cond do
      map_size(state.typing_users) > 0 ->
        names = state.typing_users |> Map.values() |> Enum.map_join(", ", &"@#{&1.username}")
        "#{names} typing..."

      is_binary(state.notice) ->
        state.notice

      true ->
        nil
    end
  end

  defp current_room_label(state) do
    case Enum.find(state.rooms, &(&1.id == state.active_room_id)) do
      nil -> "#freechat"
      entry -> entry.label
    end
  end

  defp pane_border_style(true), do: %Style{fg: :cyan, modifiers: [:bold]}
  defp pane_border_style(false), do: %Style{fg: :dark_gray}

  defp wrapped_rows(%Line{spans: spans}, inner_width) do
    char_len = Enum.reduce(spans, 0, fn span, acc -> acc + String.length(span.content) end)
    div(max(char_len - 1, 0), max(inner_width, 1)) + 1
  end
end
