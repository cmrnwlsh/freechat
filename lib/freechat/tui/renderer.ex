defmodule Freechat.TUI.Renderer do
  @moduledoc """
  Pure widget layout and styling helpers for `Freechat.TUI.ChatApp`, rendering
  `ExRatatui` panes, `WidgetList` + `Scrollbar` timeline, reply banner,
  `SlashCommands` and `@mention` autocomplete popups, and Markdown / Image
  lightbox `Popup` overlays.
  """

  alias ExRatatui.Frame
  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Markdown, Paragraph, Popup, SlashCommands, TextInput}
  alias ExRatatui.Widgets.List, as: TuiList
  alias ExRatatui.Widgets.SlashCommands.Command
  alias Freechat.TUI.{Autocomplete, Commands, ImageCache, TextWrap, Timeline}

  @min_users_pane_width 80

  @doc """
  Renders the complete TUI frame widget list for `ChatApp`.
  """
  @spec render_frame(map(), Frame.t(), [Command.t()]) :: [{ExRatatui.widget(), Rect.t()}]
  def render_frame(state, frame, commands \\ Commands.commands()) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [header_rect, body_rect] = Layout.split(area, :vertical, [{:length, 3}, {:min, 5}])

    panes = split_body_panes(body_rect, frame.width)
    center_widgets = render_center_pane(state, panes.center, commands)

    base_widgets =
      [
        {render_header(state), header_rect},
        {render_rooms_sidebar(state, panes.rooms), panes.rooms}
      ] ++ center_widgets

    with_users =
      if panes.users do
        base_widgets ++ [{render_users_sidebar(state, panes.users), panes.users}]
      else
        base_widgets
      end

    with_autocomplete = maybe_render_autocomplete(with_users, state, panes.center, commands)
    maybe_render_popup(with_autocomplete, state, area)
  end

  @doc """
  Matches registered slash commands for the current composer input when
  autocomplete is active.
  """
  @spec matching_commands(map(), [Command.t()]) :: [Command.t()]
  def matching_commands(state, commands \\ Commands.commands()) do
    Autocomplete.matching_commands(state, commands)
  end

  @doc """
  Computes the timeline `Rect` for the given `state` and terminal dimensions so
  scrolling calculations match rendered layout geometry.
  """
  @spec timeline_rect_for_frame(map(), pos_integer(), pos_integer()) :: Rect.t()
  def timeline_rect_for_frame(state, width, height) do
    area = %Rect{x: 0, y: 0, width: max(width, 1), height: max(height, 1)}
    [_header_rect, body_rect] = Layout.split(area, :vertical, [{:length, 3}, {:min, 5}])
    panes = split_body_panes(body_rect, area.width)
    [timeline_rect | _] = split_center_pane(state, panes.center)
    timeline_rect
  end

  @doc """
  Returns `true` when the terminal `width` is wide enough to render the right-hand
  Online users sidebar pane (`width >= 80`).
  """
  @spec users_pane_visible?(term()) :: boolean()
  def users_pane_visible?(width), do: is_integer(width) and width >= @min_users_pane_width

  defp split_body_panes(body_rect, width) do
    if users_pane_visible?(width) do
      [rooms, center, users] =
        Layout.split(body_rect, :horizontal, [{:length, 26}, {:fill, 1}, {:length, 24}])

      %{rooms: rooms, center: center, users: users}
    else
      [rooms, center] = Layout.split(body_rect, :horizontal, [{:length, 22}, {:fill, 1}])
      %{rooms: rooms, center: center, users: nil}
    end
  end

  defp split_center_pane(state, center_rect) do
    has_reply? = not is_nil(Map.get(state, :reply_to))
    has_status? = not is_nil(status_banner_text(state))

    constraints =
      [{:fill, 1}] ++
        if(has_reply?, do: [{:length, 1}], else: []) ++
        if(has_status?, do: [{:length, 1}], else: []) ++
        [{:length, 3}]

    Layout.split(center_rect, :vertical, constraints)
  end

  defp render_header(state) do
    active_label = current_room_label(state)

    raw_topic = state.active_room && state.active_room.topic
    topic = raw_topic |> sanitize_or_default("no topic") |> TextWrap.truncate_width(24)

    bell_mode = Map.get(state, :bell_mode, :mentions)
    img_proto = Timeline.effective_image_protocol(state)
    username = TextWrap.sanitize_single_line(state.user.username)

    line =
      Line.new([
        Span.new(" Freechat ", style: %Style{fg: :black, bg: :cyan, modifiers: [:bold]}),
        Span.new(" @#{username} ", style: %Style{fg: :green, modifiers: [:bold]}),
        Span.new("· #{active_label} ", style: %Style{fg: :white, modifiers: [:bold]}),
        Span.new("(#{topic}) ", style: %Style{fg: :dark_gray}),
        Span.new("· bell:#{bell_mode} ", style: bell_indicator_style(bell_mode)),
        Span.new("· img:#{img_proto} ", style: img_indicator_style(img_proto)),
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

  defp render_rooms_sidebar(state, rooms_rect) do
    inner_w = max(rooms_rect.width - 4, 6)
    items = Enum.map(state.rooms, &format_room_item(&1, state.active_room_id, inner_w))

    %TuiList{
      items: items,
      selected: safe_selected_idx(items, state.selected_room_idx),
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

  defp format_room_item(room, active_room_id, inner_w) do
    marker = if room.unread?, do: "● ", else: "  "
    prefix = if room.kind == :private, do: "🔒 ", else: ""
    unread_count = Map.get(room, :unread_count, 0)
    unread_badge = if unread_count > 0, do: " (#{unread_count})", else: ""
    mention_count = Map.get(room, :mention_count, 0)
    mention_tag = if mention_count > 0, do: " @#{mention_count}", else: ""

    prefix_str = "#{marker}#{prefix}"
    suffix_str = "#{unread_badge}#{mention_tag}"
    fixed_w = TextWrap.display_width(prefix_str) + TextWrap.display_width(suffix_str)
    avail_label_w = max(inner_w - fixed_w, 3)

    label =
      room.label
      |> TextWrap.sanitize_single_line()
      |> TextWrap.truncate_width(avail_label_w)

    style =
      cond do
        room.id == active_room_id -> %Style{fg: :cyan, modifiers: [:bold]}
        room.unread? -> %Style{fg: :yellow, modifiers: [:bold]}
        true -> %Style{fg: :gray}
      end

    Line.new([
      Span.new("#{prefix_str}#{label}#{suffix_str}", style: style)
    ])
  end

  defp render_center_pane(state, center_rect, commands) do
    reply_to = Map.get(state, :reply_to)
    status_line = status_banner_text(state)
    rects = split_center_pane(state, center_rect)
    [timeline_rect | rest_rects] = rects

    {reply_widgets, rest_rects} = maybe_take_reply_banner(reply_to, rest_rects)
    {status_widgets, [composer_rect]} = maybe_take_status_banner(status_line, rest_rects)

    Timeline.render_widgets(state, timeline_rect, commands: commands) ++
      reply_widgets ++
      status_widgets ++
      [{render_composer(state), composer_rect}]
  end

  defp maybe_take_reply_banner(nil, rects), do: {[], rects}

  defp maybe_take_reply_banner(reply_to, [reply_rect | rest]) do
    max_w = max(reply_rect.width - 2, 10)
    tag_prefix = if reply_to.tag, do: "##{reply_to.tag} ", else: ""
    author = TextWrap.sanitize_single_line(reply_to.author)
    preview = TextWrap.sanitize_single_line(reply_to.preview)

    text =
      TextWrap.truncate_width(
        "↳ Replying to #{tag_prefix}@#{author}: #{preview} (Esc to cancel)",
        max_w
      )

    widget = %Paragraph{
      text: [Line.new([Span.new(" " <> text, style: %Style{fg: :cyan, modifiers: [:bold]})])]
    }

    {[{widget, reply_rect}], rest}
  end

  defp maybe_take_status_banner(nil, rects), do: {[], rects}

  defp maybe_take_status_banner(status_line, [notice_rect | rest]) do
    clean = TextWrap.sanitize_single_line(status_line)

    widget = %Paragraph{
      text: [Line.new([Span.new(" " <> clean, style: %Style{fg: :yellow})])]
    }

    {[{widget, notice_rect}], rest}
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

  defp render_users_sidebar(state, users_rect) do
    inner_w = max(users_rect.width - 4, 8)
    items = Enum.map(state.online_users, &format_online_user_item(&1, inner_w))

    %TuiList{
      items: items,
      selected: safe_selected_idx(items, state.selected_user_idx),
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

  defp format_online_user_item(entry, inner_w) do
    badges = Enum.map_join(entry.transports, ",", &Atom.to_string/1)
    username = TextWrap.sanitize_single_line(entry.username)
    primary = TextWrap.truncate_width("#{username} [#{badges}]", max(inner_w - 2, 4))

    header_line =
      Line.new([
        Span.new("● ", style: %Style{fg: :green}),
        Span.new(primary, style: %Style{fg: :white})
      ])

    display_line = optional_user_subline(Map.get(entry, :display_name), inner_w, :gray)
    status_line = optional_user_subline(Map.get(entry, :status), inner_w, :dark_gray)

    [header_line] ++ display_line ++ status_line
  end

  defp optional_user_subline(value, inner_w, color) when is_binary(value) do
    clean = TextWrap.sanitize_single_line(value)

    if clean == "" do
      []
    else
      truncated = TextWrap.truncate_width(clean, max(inner_w - 2, 4))
      [Line.new([Span.new("  " <> truncated, style: %Style{fg: color})])]
    end
  end

  defp optional_user_subline(_value, _inner_w, _color), do: []

  defp maybe_render_autocomplete(widgets, state, center_rect, commands) do
    case Autocomplete.match(state, commands) do
      :none ->
        widgets

      {:slash, matched} ->
        selected = min(state.autocomplete_idx, max(length(matched) - 1, 0))

        popup_widgets =
          SlashCommands.render_autocomplete(matched,
            area: center_rect,
            selected: selected,
            percent_width: 72,
            percent_height: 45
          )

        widgets ++ popup_widgets

      {:mention, _ctx, candidates} ->
        widgets ++ render_mention_autocomplete(candidates, center_rect, state.autocomplete_idx)
    end
  end

  defp render_mention_autocomplete(candidates, center_rect, autocomplete_idx) do
    selected = min(autocomplete_idx, max(length(candidates) - 1, 0))
    max_w = max(div(center_rect.width * 72, 100) - 4, 16)
    items = Enum.map(candidates, &format_mention_item(&1, max_w))

    list = %TuiList{
      items: items,
      selected: safe_selected_idx(items, selected),
      highlight_style: %Style{fg: :cyan, modifiers: [:bold]},
      style: %Style{fg: :white}
    }

    popup = %Popup{
      content: list,
      block: %Block{
        title: "Mentions",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      },
      percent_width: 72,
      percent_height: 45
    }

    [{popup, center_rect}]
  end

  defp format_mention_item(candidate, max_w) do
    dot = if candidate.online?, do: "● ", else: "○ "
    username = TextWrap.sanitize_single_line(candidate.username)
    display = format_suffix(candidate.display_name, " (", ")")
    status = format_suffix(candidate.status, " — ", "")
    label = TextWrap.truncate_width("#{dot}@#{username}#{display}#{status}", max_w)
    Line.new([Span.new(label, style: %Style{fg: :white})])
  end

  defp format_suffix(value, prefix, suffix) when is_binary(value) do
    clean = TextWrap.sanitize_single_line(value)
    if clean == "", do: "", else: prefix <> clean <> suffix
  end

  defp format_suffix(_value, _prefix, _suffix), do: ""

  defp maybe_render_popup(widgets, %{popup: nil}, _area), do: widgets

  defp maybe_render_popup(widgets, %{popup: %{kind: :image} = popup_state} = state, area) do
    widgets ++ [{render_image_lightbox(state, popup_state, area), area}]
  end

  defp maybe_render_popup(widgets, %{popup: %{title: title, markdown: md}}, area) do
    clean_title = TextWrap.sanitize_single_line(title)

    popup = %Popup{
      content: %Markdown{content: md, wrap: true},
      block: %Block{
        title: "#{clean_title} (Esc to close)",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      },
      percent_width: 75,
      percent_height: 70
    }

    widgets ++ [{popup, area}]
  end

  defp render_image_lightbox(state, %{tag: tag, attachment: att}, area) do
    fname = TextWrap.sanitize_single_line(Map.get(att, :filename) || "image")
    dims = "#{Map.get(att, :width) || "?"}×#{Map.get(att, :height) || "?"}"
    tag_prefix = if tag, do: "##{tag} ", else: ""
    title = "#{tag_prefix}#{fname} (#{dims}) — Esc to close"
    proto = Timeline.effective_image_protocol(state)
    lookup = lookup_image(state, Map.get(att, :id))
    content = lightbox_content(proto, lookup, fname, dims, area)

    %Popup{
      content: content,
      block: %Block{
        title: title,
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      },
      percent_width: 85,
      percent_height: 85
    }
  end

  defp lightbox_content(_proto, _lookup, fname, dims, %Rect{width: w, height: h})
       when w < 12 or h < 6 do
    %Paragraph{
      text: [
        Line.new([Span.new("#{fname} (#{dims})", style: %Style{fg: :white})]),
        Line.new([Span.new("Resize terminal to view.", style: %Style{fg: :yellow})])
      ],
      wrap: true
    }
  end

  defp lightbox_content(:off, _lookup, _fname, _dims, _area) do
    %Paragraph{
      text: [
        Line.new([
          Span.new("Images are off. Run /imgproto auto to view.", style: %Style{fg: :yellow})
        ])
      ],
      wrap: true
    }
  end

  defp lightbox_content(_proto, {:ok, img}, _fname, _dims, _area), do: img

  defp lightbox_content(_proto, :loading, fname, dims, _area) do
    %Paragraph{
      text: [Line.new([Span.new("Loading #{fname} (#{dims})...", style: %Style{fg: :cyan})])],
      wrap: true
    }
  end

  defp lightbox_content(_proto, {:error, _reason}, fname, _dims, _area) do
    %Paragraph{
      text: [
        Line.new([Span.new("Preview unavailable for #{fname}.", style: %Style{fg: :red})])
      ],
      wrap: true
    }
  end

  defp lightbox_content(_proto, :miss, fname, dims, _area) do
    %Paragraph{
      text: [
        Line.new([Span.new("Preparing #{fname} (#{dims})...", style: %Style{fg: :dark_gray})])
      ],
      wrap: true
    }
  end

  defp lookup_image(%{image_cache: %ImageCache{} = cache}, id), do: ImageCache.lookup(cache, id)
  defp lookup_image(_state, _id), do: :miss

  defp status_banner_text(state) do
    unread_below = Map.get(state, :unread_below_count, 0)
    scrolled_up? = Map.get(state, :scroll_back, 0) > 0

    cond do
      map_size(state.typing_users) > 0 ->
        names = state.typing_users |> Map.values() |> Enum.map_join(", ", &"@#{&1.username}")
        "#{names} typing..."

      unread_below > 0 and scrolled_up? ->
        format_unread_below_banner(unread_below, state.notice)

      is_binary(state.notice) ->
        state.notice

      true ->
        nil
    end
  end

  defp format_unread_below_banner(count, notice) when is_binary(notice) and notice != "" do
    "↓ #{count} new message(s) below — #{notice}"
  end

  defp format_unread_below_banner(count, _notice) do
    "↓ #{count} new message(s) below (PageDown to jump)"
  end

  defp current_room_label(state) do
    case Enum.find(state.rooms, &(&1.id == state.active_room_id)) do
      nil -> "#freechat"
      entry -> TextWrap.sanitize_single_line(entry.label)
    end
  end

  defp sanitize_or_default(value, default) do
    clean = TextWrap.sanitize_single_line(value)
    if clean == "", do: default, else: clean
  end

  defp safe_selected_idx([], _idx), do: nil

  defp safe_selected_idx(items, idx) when is_integer(idx) and idx >= 0 do
    min(idx, length(items) - 1)
  end

  defp safe_selected_idx(_items, _idx), do: 0

  defp bell_indicator_style(:all), do: %Style{fg: :yellow, modifiers: [:bold]}
  defp bell_indicator_style(:mentions), do: %Style{fg: :green}
  defp bell_indicator_style(_off), do: %Style{fg: :dark_gray}

  defp img_indicator_style(:off), do: %Style{fg: :dark_gray}
  defp img_indicator_style(_proto), do: %Style{fg: :magenta}

  defp pane_border_style(true), do: %Style{fg: :cyan, modifiers: [:bold]}
  defp pane_border_style(false), do: %Style{fg: :dark_gray}
end
