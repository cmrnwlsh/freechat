defmodule Freechat.TUI.Timeline do
  @moduledoc """
  Builds the `%ExRatatui.Widgets.WidgetList{}` and `%ExRatatui.Widgets.Scrollbar{}`
  timeline pane for `Freechat.TUI.ChatApp`, handling multi-line messages, quoted
  replies, reaction pills, the unread divider, `:timeline` message selection,
  and clipping/overlay-guarded inline image rendering.
  """

  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Paragraph, Scrollbar, WidgetList}
  alias Freechat.Chat.Message
  alias Freechat.TUI.{Autocomplete, ImageCache, MessageTags, TextWrap}

  @inline_token_regex ~r/(`[^`\n]+`|\*\*[^*\n]+\*\*|(?:^|[^a-zA-Z0-9_-])@[a-z0-9][a-z0-9_-]{1,23})/i
  @concrete_protocols [:halfblocks, :kitty, :sixel, :iterm2]
  @graphics_protocols [:kitty, :sixel, :iterm2]

  @doc """
  Returns the effective image rendering protocol for `state`.
  """
  @spec effective_image_protocol(map()) :: :off | :halfblocks | :kitty | :sixel | :iterm2
  def effective_image_protocol(state) do
    detected =
      case Map.get(state, :detected_image_protocol, :halfblocks) do
        proto when proto in @concrete_protocols -> proto
        _ -> :halfblocks
      end

    case Map.get(state, :image_protocol_mode, :auto) do
      :off -> :off
      :auto -> detected
      proto when proto in @concrete_protocols -> proto
      _ -> detected
    end
  end

  @doc """
  Returns `true` when `message` was authored by someone other than
  `current_user_id` and arrived after `watermark` (or `watermark` is `nil`).
  """
  @spec unread_message?(map(), binary() | nil, DateTime.t() | nil) :: boolean()
  def unread_message?(%{user_id: uid, inserted_at: %DateTime{} = ts}, current_user_id, watermark) do
    uid != current_user_id and
      (is_nil(watermark) or DateTime.compare(ts, watermark) == :gt)
  end

  def unread_message?(_message, _current_user_id, _watermark), do: false

  @doc """
  Computes the maximum inline thumbnail height in rows for a timeline viewport
  of `inner_height` rows.
  """
  @spec max_inline_image_rows(pos_integer()) :: pos_integer()
  def max_inline_image_rows(inner_height) do
    inner_height
    |> Kernel.-(2)
    |> max(2)
    |> min(10)
    |> min(max(inner_height, 1))
  end

  @doc """
  Estimates the rendered row height (text lines + inline attachment slots) of a
  single message at `inner_width` and `inner_height`.
  """
  @spec estimate_message_rows(map(), map(), pos_integer(), pos_integer()) :: pos_integer()
  def estimate_message_rows(state, message, inner_width, inner_height) do
    w = max(inner_width, 1)
    h = max(inner_height, 1)
    tag = message_tag_for(state, message.id)
    lines = build_message_lines(message, tag, false, state, w)
    para_h = max(TextWrap.wrapped_lines_rows(lines, w), 1)
    font_size = Map.get(state, :font_size, {10, 20})
    max_rows = max_inline_image_rows(h)

    att_rows =
      message
      |> message_attachments()
      |> Enum.reduce(0, fn att, acc ->
        acc + ImageCache.inline_image_rows(att, w, font_size, max_rows)
      end)

    para_h + att_rows
  end

  @doc """
  Computes the `scroll_back` value needed to keep `message_idx` visible inside
  `rect` with `top_clip == 0` whenever possible.
  """
  @spec compute_scroll_back_for_message(map(), non_neg_integer(), Rect.t()) :: non_neg_integer()
  def compute_scroll_back_for_message(%{messages: []}, _message_idx, _rect), do: 0

  def compute_scroll_back_for_message(state, message_idx, %Rect{} = rect) do
    inner_w = max(rect.width - 2, 1)
    inner_h = max(rect.height - 2, 1)
    {entries, total_rows, _sel} = build_entries(state, inner_w, inner_h)
    max_scroll = max(total_rows - inner_h, 0)
    scroll_row = max(max_scroll - Map.get(state, :scroll_back, 0), 0)

    case find_message_entry(entries, message_idx) do
      nil ->
        Map.get(state, :scroll_back, 0)

      {item_top, item_h} ->
        new_scroll_row = target_scroll_row(item_top, item_h, scroll_row, inner_h)
        max(max_scroll - new_scroll_row, 0)
    end
  end

  @doc """
  Computes the maximum valid `scroll_back` row offset for `state` inside `rect`.
  """
  @spec max_scroll(map(), Rect.t()) :: non_neg_integer()
  def max_scroll(%{messages: []}, _rect), do: 0

  def max_scroll(state, %Rect{} = rect) do
    inner_w = max(rect.width - 2, 1)
    inner_h = max(rect.height - 2, 1)
    {_entries, total_rows, _sel} = build_entries(state, inner_w, inner_h)
    max(total_rows - inner_h, 0)
  end

  @doc """
  Computes the updated `scroll_back` offset when transitioning from `old_state`
  in `old_rect` to `new_state` in `new_rect`, keeping visible content anchored
  at its prior screen row even when viewport height and tall inline image slots
  shrink simultaneously.
  """
  @spec preserve_scroll_back(map(), Rect.t(), map(), Rect.t()) :: non_neg_integer()
  def preserve_scroll_back(old_state, %Rect{} = old_rect, new_state, %Rect{} = new_rect) do
    old_inner_w = max(old_rect.width - 2, 1)
    old_inner_h = max(old_rect.height - 2, 1)
    new_inner_w = max(new_rect.width - 2, 1)
    new_inner_h = max(new_rect.height - 2, 1)

    {old_entries, old_total, _} = build_entries(old_state, old_inner_w, old_inner_h)
    {new_entries, new_total, _} = build_entries(new_state, new_inner_w, new_inner_h)

    old_max = max(old_total - old_inner_h, 0)
    new_max = max(new_total - new_inner_h, 0)
    old_scroll_back = Map.get(old_state, :scroll_back, 0)

    cond do
      old_scroll_back > old_max ->
        max(old_scroll_back + (new_total - old_total) + (old_inner_h - new_inner_h), 1)

      new_max == 0 ->
        0

      true ->
        old_scroll_row = max(old_max - old_scroll_back, 0)
        visible_limit = old_scroll_row + min(old_inner_h, new_inner_h)

        target_row =
          resolve_preserved_scroll_row(old_entries, new_entries, old_scroll_row, visible_limit)

        (new_max - target_row) |> max(1) |> min(new_max)
    end
  end

  @doc """
  Renders the timeline `%WidgetList{}` (and `%Scrollbar{}` when content exceeds
  the viewport height) for `state` inside `rect`.
  """
  @spec render_widgets(map(), Rect.t(), keyword()) :: [{ExRatatui.widget(), Rect.t()}]
  def render_widgets(state, rect, opts \\ [])

  def render_widgets(%{messages: []} = state, %Rect{} = rect, _opts) do
    empty_line =
      Line.new([
        Span.new("No messages yet. Say hello or type /help!", style: %Style{fg: :dark_gray})
      ])

    empty_widget = %Paragraph{text: [empty_line], wrap: true}

    widget_list = %WidgetList{
      items: [{empty_widget, 1}],
      selected: nil,
      scroll_offset: 0,
      block: timeline_block(state)
    }

    [{widget_list, rect}]
  end

  def render_widgets(state, %Rect{} = rect, opts) do
    inner_w = max(rect.width - 2, 1)
    inner_h = max(rect.height - 2, 1)
    {entries, total_rows, selected_widget_idx} = build_entries(state, inner_w, inner_h)

    max_scroll = max(total_rows - inner_h, 0)
    scroll_row = max(max_scroll - Map.get(state, :scroll_back, 0), 0)
    viewport_start = min(scroll_row, total_rows)
    viewport_end = viewport_start + inner_h

    ctx = %{
      state: state,
      inner_w: inner_w,
      inner_h: inner_h,
      real_inner_h: max(rect.height - 2, 0),
      viewport_start: viewport_start,
      viewport_end: viewport_end,
      proto: effective_image_protocol(state),
      overlay_open?: overlay_open?(state, opts)
    }

    items = Enum.map(entries, &materialize_entry(&1, ctx))

    widget_list = %WidgetList{
      items: items,
      selected: if(items == [], do: nil, else: selected_widget_idx),
      highlight_style: %Style{bg: :dark_gray},
      scroll_offset: scroll_row,
      block: timeline_block(state)
    }

    if total_rows > inner_h do
      scrollbar = %Scrollbar{
        orientation: :vertical_right,
        content_length: max_scroll + 1,
        position: scroll_row,
        viewport_content_length: inner_h,
        thumb_style: %Style{fg: :cyan},
        track_style: %Style{fg: :dark_gray}
      }

      [{widget_list, rect}, {scrollbar, rect}]
    else
      [{widget_list, rect}]
    end
  end

  defp build_entries(state, inner_w, inner_h) do
    unread_idx = unread_divider_index(state)
    font_size = Map.get(state, :font_size, {10, 20})
    max_rows = max_inline_image_rows(inner_h)

    layout = %{
      state: state,
      inner_w: inner_w,
      font_size: font_size,
      max_rows: max_rows,
      unread_idx: unread_idx
    }

    initial = {[], 0, 0, nil}

    {rev_entries, total_rows, _item_idx, selected_widget_idx} =
      state.messages
      |> Enum.with_index()
      |> Enum.reduce(initial, &accumulate_message_entries(&1, &2, layout))

    {Enum.reverse(rev_entries), total_rows, selected_widget_idx}
  end

  defp accumulate_message_entries({msg, msg_idx}, acc, layout) do
    acc
    |> maybe_add_divider(msg_idx, layout.unread_idx)
    |> add_message_entry(msg, msg_idx, layout)
    |> add_attachment_entries(msg, layout)
  end

  defp maybe_add_divider({entries, row, idx, sel}, msg_idx, msg_idx) when is_integer(msg_idx) do
    {[{:divider, row, 1} | entries], row + 1, idx + 1, sel}
  end

  defp maybe_add_divider(acc, _msg_idx, _unread_idx), do: acc

  defp add_message_entry({entries, row, idx, sel}, msg, msg_idx, layout) do
    state = layout.state
    selected? = state.focus == :timeline and Map.get(state, :selected_message_idx) == msg_idx
    tag = message_tag_for(state, msg.id)
    lines = build_message_lines(msg, tag, selected?, state, layout.inner_w)
    para_h = max(TextWrap.wrapped_lines_rows(lines, layout.inner_w), 1)
    next_sel = if selected?, do: idx, else: sel
    entry = {:message, msg_idx, lines, selected?, row, para_h}
    {[entry | entries], row + para_h, idx + 1, next_sel}
  end

  defp add_attachment_entries(acc, msg, layout) do
    tag = message_tag_for(layout.state, msg.id)

    msg
    |> message_attachments()
    |> Enum.reduce(acc, fn att, {entries, row, idx, sel} ->
      slot_h =
        ImageCache.inline_image_rows(att, layout.inner_w, layout.font_size, layout.max_rows)

      entry = {:attachment, att, tag, row, slot_h}
      {[entry | entries], row + slot_h, idx + 1, sel}
    end)
  end

  defp materialize_entry({:divider, _top, h}, _ctx) do
    divider = %Paragraph{
      text: [
        Line.new([Span.new("── New messages ──", style: %Style{fg: :yellow, modifiers: [:bold]})])
      ],
      alignment: :center
    }

    {divider, h}
  end

  defp materialize_entry({:message, _msg_idx, lines, selected?, _top, h}, _ctx) do
    para_style = if selected?, do: %Style{bg: :dark_gray}, else: %Style{}
    {%Paragraph{text: lines, wrap: true, style: para_style}, h}
  end

  defp materialize_entry({:attachment, att, tag, item_top, slot_h}, ctx) do
    item_bottom = item_top + slot_h

    fully_visible? =
      slot_h > 0 and item_top >= ctx.viewport_start and item_bottom <= ctx.viewport_end

    off_screen? = item_bottom <= ctx.viewport_start or item_top >= ctx.viewport_end
    can_render? = allow_inline_image?(ctx, fully_visible?, off_screen?)
    lookup = lookup_cached_image(ctx.state, att.id)

    widget =
      if can_render? and match?({:ok, _img}, lookup) do
        {:ok, img} = lookup
        img
      else
        render_attachment_placeholder(att, tag, ctx.proto, lookup, can_render?)
      end

    {widget, slot_h}
  end

  defp allow_inline_image?(%{proto: :off}, _fully_visible?, _off_screen?), do: false

  defp allow_inline_image?(%{real_inner_h: h}, _fully_visible?, _off_screen?) when h < 1,
    do: false

  defp allow_inline_image?(%{proto: :halfblocks, inner_w: w}, _fully, off_screen?) do
    not off_screen? and w >= 2
  end

  defp allow_inline_image?(%{proto: proto, inner_w: w, overlay_open?: overlay?}, fully?, _off)
       when proto in @graphics_protocols do
    fully? and not overlay? and w >= 2
  end

  defp allow_inline_image?(_ctx, _fully_visible?, _off_screen?), do: false

  defp render_attachment_placeholder(att, tag, proto, lookup, can_render?) do
    fname = TextWrap.sanitize_single_line(Map.get(att, :filename) || "image")
    dims = "#{Map.get(att, :width) || "?"}×#{Map.get(att, :height) || "?"}"
    status = placeholder_status(proto, lookup, can_render?, tag)

    line =
      Line.new([
        Span.new("│ [📷 #{fname} (#{dims}) — #{status}]", style: %Style{fg: :dark_gray})
      ])

    %Paragraph{text: [line], wrap: true}
  end

  defp placeholder_status(:off, _lookup, _can_render?, _tag), do: "images off"
  defp placeholder_status(_proto, :loading, _can_render?, _tag), do: "loading..."

  defp placeholder_status(_proto, {:error, _reason}, _can_render?, _tag),
    do: "preview unavailable"

  defp placeholder_status(_proto, _lookup, false, tag) do
    view_hint = if tag, do: "/view ##{tag}", else: "/view"
    "#{view_hint}"
  end

  defp placeholder_status(_proto, _lookup, true, tag) do
    if tag, do: "/view ##{tag}", else: "/view"
  end

  defp build_message_lines(message, tag, selected?, state, inner_w) do
    reply_lines = build_reply_quote_lines(message, inner_w)
    body_lines = build_body_lines(message, tag, selected?, state)
    reaction_lines = build_reaction_lines(message, state.user.id)
    attachment_lines = build_attachment_caption_lines(message, tag)

    reply_lines ++ body_lines ++ reaction_lines ++ attachment_lines
  end

  defp build_reply_quote_lines(%{reply_to_deleted: true}, _inner_w) do
    [
      Line.new([
        Span.new("│ ↳ Original message deleted",
          style: %Style{fg: :dark_gray, modifiers: [:italic]}
        )
      ])
    ]
  end

  defp build_reply_quote_lines(%{reply_to: %Message{} = parent}, inner_w) do
    author = reply_author_label(parent.user)
    raw = String.trim(parent.body || "")

    preview =
      if raw == "" do
        "[image]"
      else
        raw
        |> TextWrap.sanitize_single_line()
        |> TextWrap.truncate_width(max(inner_w - 18, 12))
      end

    [
      Line.new([
        Span.new("│ ↳ ", style: %Style{fg: :cyan}),
        Span.new(author <> ": ", style: %Style{fg: :cyan, modifiers: [:bold]}),
        Span.new(preview, style: %Style{fg: :dark_gray})
      ])
    ]
  end

  defp build_reply_quote_lines(_message, _inner_w), do: []

  defp build_body_lines(message, tag, selected?, state) do
    [first_raw | rest_raw] = TextWrap.split_lines(message.body || "")
    attachments? = message_attachments(message) != []

    first_text =
      if first_raw == "" and rest_raw == [] and attachments? do
        "[image]"
      else
        first_raw
      end

    header_spans = build_header_spans(message, tag, selected?)
    tail_spans = edited_tail_spans(message)

    case rest_raw do
      [] ->
        [
          Line.new(
            header_spans ++ style_inline_body(first_text, state.user.username) ++ tail_spans
          )
        ]

      continuations ->
        first_line = Line.new(header_spans ++ style_inline_body(first_text, state.user.username))
        cont_lines = build_continuation_lines(continuations, state.user.username, tail_spans)
        [first_line | cont_lines]
    end
  end

  defp build_continuation_lines(lines, current_username, tail_spans) do
    last_idx = length(lines) - 1

    lines
    |> Enum.with_index()
    |> Enum.map(fn {line_text, idx} ->
      suffix = if idx == last_idx, do: tail_spans, else: []

      Line.new(
        [Span.new("│ ", style: %Style{fg: :dark_gray})] ++
          style_inline_body(line_text, current_username) ++ suffix
      )
    end)
  end

  defp build_header_spans(message, tag, selected?) do
    ts = format_timestamp(message.inserted_at)
    author = format_message_author(message.user)
    origin_tag = Atom.to_string(message.origin || :web)
    origin_color = if message.origin == :ssh, do: :green, else: :magenta

    sel_spans =
      if selected?, do: [Span.new("▸ ", style: %Style{fg: :yellow, modifiers: [:bold]})], else: []

    tag_spans = if tag, do: [Span.new("##{tag} ", style: %Style{fg: :yellow})], else: []

    sel_spans ++
      [Span.new("[#{ts}] ", style: %Style{fg: :dark_gray})] ++
      tag_spans ++
      [
        Span.new("<#{author}", style: %Style{fg: :cyan, modifiers: [:bold]}),
        Span.new("·#{origin_tag}", style: %Style{fg: origin_color}),
        Span.new("> ", style: %Style{fg: :cyan, modifiers: [:bold]})
      ]
  end

  defp edited_tail_spans(%{edited_at: nil}), do: []

  defp edited_tail_spans(%{edited_at: _}),
    do: [Span.new(" (edited)", style: %Style{fg: :dark_gray})]

  defp edited_tail_spans(_), do: []

  defp build_reaction_lines(%{reaction_summaries: summaries}, current_user_id)
       when is_list(summaries) and summaries != [] do
    pill_spans =
      Enum.map(summaries, fn summary ->
        reacted? = current_user_id in (Map.get(summary, :user_ids) || [])

        style =
          if reacted? do
            %Style{fg: :cyan, modifiers: [:bold]}
          else
            %Style{fg: :gray}
          end

        emoji = TextWrap.sanitize_single_line(summary.emoji)
        Span.new("[#{emoji} #{summary.count}] ", style: style)
      end)

    [Line.new([Span.new("│ ", style: %Style{fg: :dark_gray}) | pill_spans])]
  end

  defp build_reaction_lines(_message, _current_user_id), do: []

  defp build_attachment_caption_lines(message, tag) do
    view_hint = if tag, do: " — /view ##{tag}", else: ""

    message
    |> message_attachments()
    |> Enum.map(fn att ->
      fname = TextWrap.sanitize_single_line(Map.get(att, :filename) || "image")
      dims = "#{Map.get(att, :width) || "?"}×#{Map.get(att, :height) || "?"}"
      Line.new([Span.new("│ [📷 #{fname} #{dims}#{view_hint}]", style: %Style{fg: :magenta})])
    end)
  end

  defp style_inline_body("", _current_username), do: []

  defp style_inline_body(body, current_username) do
    @inline_token_regex
    |> Regex.split(body, include_captures: true, trim: true)
    |> Enum.flat_map(&style_inline_segment(&1, current_username))
  end

  defp style_inline_segment("`" <> _ = seg, _current_username)
       when byte_size(seg) >= 3 do
    if String.ends_with?(seg, "`") do
      code = String.slice(seg, 1, String.length(seg) - 2)
      [Span.new(code, style: %Style{fg: :green})]
    else
      [Span.new(seg, style: %Style{fg: :white})]
    end
  end

  defp style_inline_segment("**" <> _ = seg, _current_username)
       when byte_size(seg) >= 5 do
    if String.ends_with?(seg, "**") do
      inner = String.slice(seg, 2, String.length(seg) - 4)
      [Span.new(inner, style: %Style{fg: :white, modifiers: [:bold]})]
    else
      [Span.new(seg, style: %Style{fg: :white})]
    end
  end

  defp style_inline_segment(seg, current_username) do
    case Regex.run(~r/^(.*(?:^|[^a-zA-Z0-9_-]))(@[a-z0-9][a-z0-9_-]{1,23})$/i, seg) do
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

  defp timeline_block(state) do
    label = current_room_label(state)

    title =
      if state.focus == :timeline do
        "#{label} [j/k r e 1-6 v d Esc]"
      else
        label
      end

    %Block{
      title: title,
      borders: [:all],
      border_type: :rounded,
      border_style: pane_border_style(state.focus == :timeline)
    }
  end

  defp current_room_label(state) do
    case Enum.find(Map.get(state, :rooms, []), &(&1.id == Map.get(state, :active_room_id))) do
      nil -> "#freechat"
      entry -> TextWrap.sanitize_single_line(entry.label)
    end
  end

  defp pane_border_style(true), do: %Style{fg: :cyan, modifiers: [:bold]}
  defp pane_border_style(false), do: %Style{fg: :dark_gray}

  defp unread_divider_index(state) do
    if Map.get(state, :unread_divider_active?, false) do
      watermark = Map.get(state, :unread_watermark)
      user_id = current_user_id(state)
      Enum.find_index(state.messages, &unread_message?(&1, user_id, watermark))
    else
      nil
    end
  end

  defp current_user_id(%{user: %{id: id}}), do: id
  defp current_user_id(_state), do: nil

  defp message_tag_for(%{message_tags: %MessageTags{} = tags}, id),
    do: MessageTags.tag_for(tags, id)

  defp message_tag_for(_state, _id), do: nil

  defp lookup_cached_image(%{image_cache: %ImageCache{} = cache}, id),
    do: ImageCache.lookup(cache, id)

  defp lookup_cached_image(_state, _id), do: :miss

  defp message_attachments(%{attachments: attachments}) when is_list(attachments), do: attachments
  defp message_attachments(_message), do: []

  defp overlay_open?(state, opts) do
    commands = Keyword.get(opts, :commands)

    autocomplete_open? =
      if is_list(commands),
        do: Autocomplete.active?(state, commands),
        else: Autocomplete.active?(state)

    not is_nil(Map.get(state, :popup)) or autocomplete_open?
  end

  defp format_timestamp(%DateTime{} = ts), do: Calendar.strftime(ts, "%H:%M")
  defp format_timestamp(_), do: "--:--"

  defp format_message_author(%{username: username} = user) when is_binary(username) do
    clean_username = TextWrap.sanitize_single_line(username)
    clean_display = TextWrap.sanitize_single_line(Map.get(user, :display_name))

    if clean_display != "" and String.downcase(clean_display) != String.downcase(clean_username) do
      "#{clean_display} (@#{clean_username})"
    else
      clean_username
    end
  end

  defp format_message_author(_), do: "unknown"

  defp reply_author_label(%{username: username} = user) when is_binary(username) do
    clean_display = TextWrap.sanitize_single_line(Map.get(user, :display_name))
    if clean_display != "", do: clean_display, else: TextWrap.sanitize_single_line(username)
  end

  defp reply_author_label(_), do: "unknown"

  defp find_message_entry(entries, message_idx) do
    Enum.find_value(entries, fn
      {:message, ^message_idx, _lines, _selected?, item_top, item_h} -> {item_top, item_h}
      _other -> nil
    end)
  end

  defp resolve_preserved_scroll_row(old_entries, new_entries, old_scroll_row, visible_limit) do
    case find_visible_message_anchor(old_entries, old_scroll_row, visible_limit) do
      {key, screen_y} ->
        case find_entry_bounds_by_key(new_entries, key) do
          {new_top, _new_h} -> max(new_top - screen_y, 0)
          nil -> old_scroll_row
        end

      nil ->
        preserve_by_covering_entry(old_entries, new_entries, old_scroll_row)
    end
  end

  defp find_visible_message_anchor(entries, old_scroll_row, visible_limit) do
    Enum.find_value(entries, fn
      {:message, msg_idx, _lines, _sel, top, _h}
      when top >= old_scroll_row and top < visible_limit ->
        {{:message, msg_idx}, top - old_scroll_row}

      _other ->
        nil
    end)
  end

  defp preserve_by_covering_entry(old_entries, new_entries, old_scroll_row) do
    case find_covering_entry(old_entries, old_scroll_row) do
      {key, offset} ->
        case find_entry_bounds_by_key(new_entries, key) do
          {new_top, new_h} -> new_top + min(offset, max(new_h - 1, 0))
          nil -> old_scroll_row
        end

      nil ->
        old_scroll_row
    end
  end

  defp find_covering_entry(entries, scroll_row) do
    Enum.find_value(entries, fn entry ->
      {key, top, h} = entry_key_and_bounds(entry)
      if top <= scroll_row and scroll_row < top + h, do: {key, scroll_row - top}, else: nil
    end)
  end

  defp find_entry_bounds_by_key(entries, target_key) do
    Enum.find_value(entries, fn entry ->
      {key, top, h} = entry_key_and_bounds(entry)
      if key == target_key, do: {top, h}, else: nil
    end)
  end

  defp entry_key_and_bounds({:divider, top, h}), do: {:divider, top, h}

  defp entry_key_and_bounds({:message, msg_idx, _lines, _sel, top, h}),
    do: {{:message, msg_idx}, top, h}

  defp entry_key_and_bounds({:attachment, att, _tag, top, h}),
    do: {{:attachment, att.id}, top, h}

  defp target_scroll_row(item_top, item_h, scroll_row, inner_h) do
    viewport_end = scroll_row + inner_h

    cond do
      item_top < scroll_row ->
        item_top

      item_top + item_h > viewport_end and item_h <= inner_h ->
        item_top + item_h - inner_h

      item_top + item_h > viewport_end ->
        item_top

      true ->
        scroll_row
    end
  end
end
