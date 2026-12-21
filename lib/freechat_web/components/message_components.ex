defmodule FreechatWeb.MessageComponents do
  @moduledoc """
  Timeline message components for `FreechatWeb.ChatLive`, including stream-safe
  unread dividers, reply quote bars, inline image attachments, full-screen image
  lightbox, touch-friendly message actions with two-step delete confirmation,
  grouped reaction pills, and the quick-reaction picker popover.
  """

  use FreechatWeb, :html

  alias Freechat.Chat.Emojis
  alias FreechatWeb.MessageFormatter

  attr :id, :string, required: true
  attr :message, :map, required: true
  attr :current_user, :map, required: true
  attr :active_entry, :map, default: nil
  attr :show_unread_divider, :boolean, default: false
  attr :reaction_picker_open, :boolean, default: false
  attr :confirming_delete, :boolean, default: false

  def message_item(assigns) do
    assigns = assign(assigns, :attachments, message_attachments_list(assigns.message))

    ~H"""
    <div id={@id} class="space-y-2 rounded-xl transition-all duration-300">
      <.unread_divider :if={@show_unread_divider} message_id={@message.id} />

      <div class="flex items-start gap-3.5 group rounded-xl px-2 py-1 -mx-2 hover:bg-zinc-900/50 transition-colors">
        <div class={[
          "size-9 rounded-xl bg-indigo-600/20 border border-indigo-500/30",
          "flex items-center justify-center text-sm font-bold text-indigo-300 shrink-0"
        ]}>
          {avatar_initial(@message.user)}
        </div>

        <div
          class="min-w-0 flex-1"
          phx-click-away={@reaction_picker_open && "close_reaction_picker"}
        >
          <div
            data-role="message-header"
            class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5 min-w-0"
          >
            <span class="font-semibold text-sm text-white truncate max-w-full">
              {sender_name(@message.user)}
            </span>
            <span class="text-xs text-zinc-500 truncate max-w-full">
              @{sender_username(@message.user)}
            </span>
            <.origin_badge origin={@message.origin} />
            <time class="text-[11px] text-zinc-500 font-mono shrink-0">
              {Calendar.strftime(@message.inserted_at, "%H:%M")}
            </time>
            <span :if={@message.edited_at} class="text-[11px] text-zinc-500 italic shrink-0">
              (edited)
            </span>
          </div>

          <.reply_quote_bar
            :if={@message.reply_to_id || @message.reply_to_deleted}
            message={@message}
          />

          <div
            :if={is_binary(@message.body) and @message.body != ""}
            phx-no-format
            class="mt-0.5 text-sm text-zinc-200 whitespace-pre-wrap break-words"
          >{format_message_body(@message, @current_user)}</div>

          <.message_attachments
            :if={@attachments != []}
            message={@message}
            attachments={@attachments}
          />

          <.reaction_pills
            message={@message}
            current_user={@current_user}
            reaction_picker_open={@reaction_picker_open}
          />

          <.message_actions
            message={@message}
            current_user={@current_user}
            active_entry={@active_entry}
            reaction_picker_open={@reaction_picker_open}
            confirming_delete={@confirming_delete}
          />

          <.reaction_picker :if={@reaction_picker_open} message={@message} />

          <.delete_confirm_banner
            :if={@confirming_delete and can_delete_message?(@message, @current_user, @active_entry)}
            message={@message}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :lightbox, :map, required: true

  def image_lightbox(assigns) do
    att = assigns.lightbox.attachment
    alt = safe_attachment_alt(att)
    meta = format_attachment_meta(att)

    assigns =
      assigns
      |> assign(:att, att)
      |> assign(:alt, alt)
      |> assign(:meta, meta)

    ~H"""
    <div
      id="image-lightbox"
      data-role="image-lightbox"
      role="dialog"
      aria-modal="true"
      aria-label={@alt}
      class="fixed inset-0 z-50 flex items-center justify-center p-3 sm:p-6"
    >
      <div
        id="image-lightbox-backdrop"
        phx-click="close_lightbox"
        aria-hidden="true"
        class="fixed inset-0 bg-black/85 backdrop-blur-sm cursor-pointer"
      />

      <div class={[
        "relative z-10 flex max-h-full max-w-5xl flex-col overflow-hidden rounded-2xl",
        "border border-zinc-800 bg-zinc-950 shadow-2xl"
      ]}>
        <div class="flex items-center justify-between gap-3 border-b border-zinc-800 px-4 py-3">
          <div class="min-w-0 flex-1">
            <p id="lightbox-filename" class="truncate text-sm font-semibold text-white">
              {@alt}
            </p>
            <p :if={@meta != ""} id="lightbox-meta" class="text-xs text-zinc-400 font-mono">
              {@meta}
            </p>
          </div>

          <div class="flex items-center gap-2 shrink-0">
            <a
              id="lightbox-download-link"
              href={~p"/attachments/#{@att.id}"}
              download={@alt}
              aria-label={"Download #{@alt}"}
              title="Download image"
              class={[
                "inline-flex items-center justify-center gap-1.5 min-h-9 min-w-9 rounded-lg",
                "border border-zinc-700 bg-zinc-800 px-3 py-1.5 text-xs font-medium text-zinc-100",
                "hover:bg-zinc-700 hover:text-white transition-colors"
              ]}
            >
              <.icon name="hero-arrow-down-tray-mini" class="size-4" />
              <span class="hidden sm:inline">Download</span>
            </a>

            <button
              type="button"
              id="close-lightbox-btn"
              phx-click="close_lightbox"
              aria-label="Close image preview"
              title="Close (Esc)"
              class={[
                "inline-flex items-center justify-center min-h-9 min-w-9 rounded-lg",
                "border border-zinc-700 bg-zinc-900 p-2 text-zinc-300",
                "hover:bg-zinc-800 hover:text-white transition-colors cursor-pointer"
              ]}
            >
              <.icon name="hero-x-mark-mini" class="size-4" />
            </button>
          </div>
        </div>

        <div class="flex items-center justify-center overflow-auto bg-black/50 p-3 sm:p-5">
          <img
            id="lightbox-image"
            src={~p"/attachments/#{@att.id}"}
            alt={@alt}
            width={@att.width}
            height={@att.height}
            class="max-h-[75vh] max-w-full w-auto h-auto rounded-lg object-contain"
          />
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Returns true when `current_user` is the author of `message` or an `:owner`
  of the active room entry.
  """
  def can_delete_message?(message, current_user, active_entry) do
    message.user_id == current_user.id or (active_entry != nil and active_entry.role == :owner)
  end

  attr :message_id, :string, required: true

  defp unread_divider(assigns) do
    ~H"""
    <div
      id={"unread-divider-#{@message_id}"}
      data-role="unread-divider"
      role="separator"
      aria-label="New messages"
      class="flex items-center gap-3 py-1"
    >
      <div class="h-px flex-1 bg-rose-500/50"></div>
      <span class={[
        "rounded-full border border-rose-500/40 bg-rose-500/15 px-2.5 py-0.5",
        "text-[11px] font-semibold uppercase tracking-wide text-rose-300"
      ]}>
        New messages
      </span>
      <div class="h-px flex-1 bg-rose-500/50"></div>
    </div>
    """
  end

  attr :message, :map, required: true
  attr :attachments, :list, required: true

  defp message_attachments(assigns) do
    count = length(assigns.attachments)

    assigns =
      assigns
      |> assign(:attachment_count, count)
      |> assign(:grid_class, attachment_container_classes(count))

    ~H"""
    <div data-role="message-attachments" class={@grid_class}>
      <button
        :for={att <- @attachments}
        type="button"
        id={"attachment-thumb-#{att.id}"}
        data-role="attachment-thumbnail"
        data-attachment-id={att.id}
        phx-click="open_lightbox"
        phx-value-message-id={@message.id}
        phx-value-attachment-id={att.id}
        aria-label={"View image #{safe_attachment_alt(att)}"}
        title={"View #{safe_attachment_alt(att)}"}
        class={attachment_button_classes(@attachment_count)}
      >
        <div class="bg-zinc-950/70">
          <img
            src={~p"/attachments/#{att.id}"}
            alt={safe_attachment_alt(att)}
            width={att.width}
            height={att.height}
            loading="lazy"
            decoding="async"
            data-role="attachment-image"
            class={attachment_img_classes(@attachment_count)}
          />
        </div>
        <div class={[
          "flex items-center justify-between gap-2 border-t border-zinc-800/80",
          "bg-zinc-900/90 px-2.5 py-1.5 text-[11px] text-zinc-400"
        ]}>
          <span class="truncate">{safe_attachment_alt(att)}</span>
          <span class="font-mono shrink-0">{format_attachment_meta(att)}</span>
        </div>
      </button>
    </div>
    """
  end

  attr :message, :map, required: true
  attr :current_user, :map, required: true
  attr :active_entry, :map, default: nil
  attr :reaction_picker_open, :boolean, default: false
  attr :confirming_delete, :boolean, default: false

  defp message_actions(assigns) do
    ~H"""
    <div data-role="message-actions" class="mt-1.5 flex flex-wrap items-center gap-1.5">
      <button
        type="button"
        id={"react-btn-#{@message.id}"}
        phx-click="toggle_reaction_picker"
        phx-value-id={@message.id}
        aria-expanded={to_string(@reaction_picker_open)}
        aria-label="Add reaction"
        title="Add reaction"
        class={[
          "inline-flex items-center justify-center gap-1 min-h-9 min-w-9 rounded-lg",
          "border px-2 py-1.5 text-xs transition-colors cursor-pointer",
          if(@reaction_picker_open,
            do: "border-indigo-500/50 bg-indigo-600/30 text-indigo-200",
            else:
              "border-zinc-800/80 bg-zinc-900/60 text-zinc-400 " <>
                "hover:border-zinc-700 hover:bg-zinc-800 hover:text-zinc-100"
          )
        ]}
      >
        <.icon name="hero-face-smile-mini" class="size-4" />
      </button>

      <button
        type="button"
        id={"reply-msg-#{@message.id}"}
        phx-click="start_reply"
        phx-value-id={@message.id}
        aria-label="Reply to message"
        title="Reply to message"
        class={[
          "inline-flex items-center justify-center gap-1 min-h-9 min-w-9 rounded-lg",
          "border border-zinc-800/80 bg-zinc-900/60 px-2 sm:px-2.5 py-1.5 text-xs",
          "text-zinc-400 hover:border-zinc-700 hover:bg-zinc-800 hover:text-zinc-100",
          "transition-colors cursor-pointer"
        ]}
      >
        <.icon name="hero-arrow-uturn-left-mini" class="size-3.5" />
        <span class="hidden sm:inline">Reply</span>
      </button>

      <button
        :if={@message.user_id == @current_user.id}
        type="button"
        id={"edit-msg-#{@message.id}"}
        phx-click="start_edit_message"
        phx-value-id={@message.id}
        aria-label="Edit message"
        title="Edit message"
        class={[
          "inline-flex items-center justify-center gap-1 min-h-9 min-w-9 rounded-lg",
          "border border-zinc-800/80 bg-zinc-900/60 px-2 sm:px-2.5 py-1.5 text-xs",
          "text-zinc-400 hover:border-zinc-700 hover:bg-zinc-800 hover:text-zinc-100",
          "transition-colors cursor-pointer"
        ]}
      >
        <.icon name="hero-pencil-mini" class="size-3.5" />
        <span class="hidden sm:inline">Edit</span>
      </button>

      <button
        :if={can_delete_message?(@message, @current_user, @active_entry)}
        type="button"
        id={"delete-msg-#{@message.id}"}
        phx-click="request_delete_message"
        phx-value-id={@message.id}
        aria-expanded={to_string(@confirming_delete)}
        aria-label="Delete message"
        title="Delete message"
        class={[
          "inline-flex items-center justify-center gap-1 min-h-9 min-w-9 rounded-lg",
          "border px-2 sm:px-2.5 py-1.5 text-xs transition-colors cursor-pointer",
          if(@confirming_delete,
            do: "border-rose-500/50 bg-rose-950/70 text-rose-200",
            else:
              "border-zinc-800/80 bg-zinc-900/60 text-rose-400 " <>
                "hover:border-rose-500/40 hover:bg-rose-950/70 hover:text-rose-200"
          )
        ]}
      >
        <.icon name="hero-trash-mini" class="size-3.5" />
        <span class="hidden sm:inline">Delete</span>
      </button>
    </div>
    """
  end

  attr :message, :map, required: true

  defp delete_confirm_banner(assigns) do
    ~H"""
    <div
      id={"delete-confirm-#{@message.id}"}
      data-role="delete-confirm"
      role="region"
      aria-label="Confirm message deletion"
      class={[
        "mt-1.5 flex flex-wrap items-center justify-between gap-2 rounded-xl",
        "border border-rose-500/40 bg-rose-950/40 px-3 py-2 text-xs text-rose-200"
      ]}
    >
      <span class="font-medium">Delete this message?</span>
      <div class="flex items-center gap-2">
        <button
          type="button"
          id={"cancel-delete-msg-#{@message.id}"}
          phx-click="cancel_delete_message"
          phx-value-id={@message.id}
          aria-label="Cancel delete"
          class={[
            "inline-flex items-center justify-center gap-1 min-h-9 min-w-9 rounded-lg",
            "border border-zinc-700 bg-zinc-900 px-3 py-1.5 text-xs font-medium text-zinc-200",
            "hover:bg-zinc-800 hover:text-white transition-colors cursor-pointer"
          ]}
        >
          Cancel
        </button>
        <button
          type="button"
          id={"confirm-delete-msg-#{@message.id}"}
          phx-click="confirm_delete_message"
          phx-value-id={@message.id}
          aria-label="Confirm delete message"
          class={[
            "inline-flex items-center justify-center gap-1 min-h-9 min-w-9 rounded-lg",
            "bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white",
            "hover:bg-rose-500 active:bg-rose-700 transition-colors cursor-pointer"
          ]}
        >
          Confirm delete
        </button>
      </div>
    </div>
    """
  end

  attr :message, :map, required: true

  defp reply_quote_bar(assigns) do
    deleted? =
      assigns.message.reply_to_deleted or not match?(%{id: _}, assigns.message.reply_to)

    assigns = assign(assigns, :deleted?, deleted?)

    ~H"""
    <div
      :if={@deleted?}
      data-role="reply-quote-deleted"
      class={[
        "mt-1 inline-flex max-w-full items-center gap-1.5 rounded-lg border-l-2 border-zinc-700",
        "bg-zinc-900/70 px-2.5 py-1 text-xs italic text-zinc-500"
      ]}
    >
      <.icon name="hero-arrow-uturn-left-mini" class="size-3 shrink-0" />
      <span class="truncate">Original message deleted</span>
    </div>

    <button
      :if={!@deleted?}
      type="button"
      data-role="reply-quote"
      data-jump-target={"messages-#{@message.reply_to.id}"}
      title="Jump to original message"
      class={[
        "mt-1 flex max-w-full items-center gap-1.5 rounded-lg border-l-2 border-indigo-500/70",
        "bg-zinc-900/70 px-2.5 py-1 text-left text-xs text-zinc-400",
        "hover:bg-zinc-800/80 hover:text-zinc-200 transition-colors cursor-pointer"
      ]}
    >
      <.icon name="hero-arrow-uturn-left-mini" class="size-3 text-indigo-400 shrink-0" />
      <span class="font-semibold text-indigo-300 shrink-0">
        {sender_name(@message.reply_to.user)}
      </span>
      <span class="truncate">{reply_preview_text(@message.reply_to)}</span>
    </button>
    """
  end

  attr :message, :map, required: true
  attr :current_user, :map, required: true
  attr :reaction_picker_open, :boolean, default: false

  defp reaction_pills(assigns) do
    summaries = Map.get(assigns.message, :reaction_summaries) || []
    assigns = assign(assigns, :summaries, summaries)

    ~H"""
    <div :if={@summaries != []} class="mt-1.5 flex flex-wrap items-center gap-1.5">
      <button
        :for={summary <- @summaries}
        type="button"
        data-role="reaction-pill"
        data-emoji={summary.emoji}
        data-reacted={to_string(user_reacted?(summary, @current_user))}
        phx-click="toggle_reaction"
        phx-value-id={@message.id}
        phx-value-emoji={summary.emoji}
        title={reaction_voters_title(summary)}
        aria-pressed={to_string(user_reacted?(summary, @current_user))}
        class={reaction_pill_classes(user_reacted?(summary, @current_user))}
      >
        <span>{summary.emoji}</span>
        <span class="font-mono text-[11px] tabular-nums">{summary.count}</span>
      </button>

      <button
        type="button"
        id={"add-reaction-btn-#{@message.id}"}
        phx-click="toggle_reaction_picker"
        phx-value-id={@message.id}
        aria-expanded={to_string(@reaction_picker_open)}
        aria-label="Add reaction"
        title="Add reaction"
        class={[
          "inline-flex items-center justify-center rounded-full border border-zinc-700/80",
          "bg-zinc-900 px-2 py-0.5 text-xs text-zinc-400",
          "hover:border-zinc-600 hover:bg-zinc-800 hover:text-zinc-100 cursor-pointer"
        ]}
      >
        <.icon name="hero-plus-mini" class="size-3.5" />
      </button>
    </div>
    """
  end

  attr :message, :map, required: true

  defp reaction_picker(assigns) do
    ~H"""
    <div
      id={"reaction-picker-#{@message.id}"}
      data-role="reaction-picker"
      role="group"
      aria-label="Quick reactions"
      class={[
        "mt-1.5 inline-flex flex-wrap items-center gap-1 rounded-xl border border-zinc-700",
        "bg-zinc-900 p-1.5 shadow-xl"
      ]}
    >
      <button
        :for={emoji <- Emojis.quick_reactions()}
        type="button"
        phx-click="toggle_reaction"
        phx-value-id={@message.id}
        phx-value-emoji={emoji}
        title={"React with #{emoji}"}
        class={[
          "inline-flex items-center justify-center min-h-9 min-w-9 rounded-lg px-2 py-1",
          "text-base hover:bg-zinc-800 transition-colors cursor-pointer"
        ]}
      >
        {emoji}
      </button>
    </div>
    """
  end

  attr :origin, :atom, required: true

  defp origin_badge(assigns) do
    ~H"""
    <span class={[
      "rounded px-1.5 py-0.5 font-mono text-[10px] font-semibold uppercase shrink-0",
      @origin == :ssh && "bg-emerald-500/15 text-emerald-300 border border-emerald-500/20",
      @origin == :web && "bg-indigo-500/15 text-indigo-300 border border-indigo-500/20"
    ]}>
      {@origin}
    </span>
    """
  end

  defp message_attachments_list(%{attachments: attachments}) when is_list(attachments),
    do: attachments

  defp message_attachments_list(_message), do: []

  defp attachment_container_classes(1), do: "mt-2 flex flex-wrap gap-2"

  defp attachment_container_classes(_count),
    do: "mt-2 grid grid-cols-1 sm:grid-cols-2 gap-2 max-w-xl"

  defp attachment_button_classes(1) do
    "block max-w-full sm:max-w-md overflow-hidden rounded-xl border border-zinc-800 " <>
      "bg-zinc-900/70 text-left hover:border-indigo-500/60 focus:outline-none " <>
      "focus:ring-2 focus:ring-indigo-500/70 transition-colors cursor-zoom-in"
  end

  defp attachment_button_classes(_count) do
    "block w-full max-w-full overflow-hidden rounded-xl border border-zinc-800 " <>
      "bg-zinc-900/70 text-left hover:border-indigo-500/60 focus:outline-none " <>
      "focus:ring-2 focus:ring-indigo-500/70 transition-colors cursor-zoom-in"
  end

  defp attachment_img_classes(1), do: "block max-h-72 w-auto max-w-full object-contain"

  defp attachment_img_classes(_count),
    do: "block max-h-60 w-auto max-w-full object-contain mx-auto"

  defp safe_attachment_alt(%{filename: name}) when is_binary(name) and name != "", do: name
  defp safe_attachment_alt(_att), do: "Image attachment"

  defp format_attachment_meta(att) do
    dims = format_attachment_dimensions(att)
    size = format_byte_size(Map.get(att, :byte_size))

    [dims, size]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp format_attachment_dimensions(%{width: w, height: h})
       when is_integer(w) and w > 0 and is_integer(h) and h > 0 do
    "#{w}×#{h}"
  end

  defp format_attachment_dimensions(_att), do: nil

  defp format_byte_size(bytes) when is_integer(bytes) and bytes >= 1_000_000 do
    "#{Float.round(bytes / 1_000_000, 1)} MB"
  end

  defp format_byte_size(bytes) when is_integer(bytes) and bytes >= 1_000 do
    "#{Float.round(bytes / 1_000, 1)} KB"
  end

  defp format_byte_size(bytes) when is_integer(bytes) and bytes > 0, do: "#{bytes} B"
  defp format_byte_size(_bytes), do: nil

  defp reaction_pill_classes(true) do
    "inline-flex items-center gap-1 rounded-full border border-indigo-400/60 " <>
      "bg-indigo-500/25 px-2 py-0.5 text-xs font-medium text-indigo-100 " <>
      "hover:bg-indigo-500/35 transition-colors cursor-pointer"
  end

  defp reaction_pill_classes(false) do
    "inline-flex items-center gap-1 rounded-full border border-zinc-700/80 " <>
      "bg-zinc-900 px-2 py-0.5 text-xs font-medium text-zinc-300 " <>
      "hover:border-zinc-600 hover:bg-zinc-800 hover:text-white transition-colors cursor-pointer"
  end

  defp user_reacted?(%{user_ids: user_ids}, %{id: user_id}) when is_list(user_ids) do
    user_id in user_ids
  end

  defp user_reacted?(_summary, _user), do: false

  defp reaction_voters_title(%{usernames: usernames})
       when is_list(usernames) and usernames != [] do
    Enum.map_join(usernames, ", ", &"@#{&1}")
  end

  defp reaction_voters_title(_summary), do: ""

  @doc """
  Formats a single-line preview of a replied-to message's body or image attachments.
  """
  @spec reply_preview_text(map() | term()) :: String.t()
  def reply_preview_text(%{body: body} = message) when is_binary(body) do
    collapsed =
      body
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if collapsed != "" do
      truncate_text(collapsed, 100)
    else
      attachment_preview_label(Map.get(message, :attachments))
    end
  end

  def reply_preview_text(message) do
    attachment_preview_label(Map.get(message, :attachments))
  end

  @doc """
  Returns the preferred display name or username for a message sender.
  """
  @spec sender_name(map() | nil) :: String.t()
  def sender_name(%{display_name: name}) when is_binary(name) and name != "", do: name
  def sender_name(%{username: username}), do: username
  def sender_name(_), do: "Unknown"

  defp attachment_preview_label([%{filename: filename}])
       when is_binary(filename) and filename != "" do
    "[Image] #{filename}"
  end

  defp attachment_preview_label([_, _ | _] = attachments) do
    "[#{length(attachments)} images]"
  end

  defp attachment_preview_label(_unloaded_or_empty), do: "[Image]"

  defp truncate_text(text, max_len) do
    if String.length(text) > max_len do
      String.slice(text, 0, max_len - 1) <> "…"
    else
      text
    end
  end

  defp sender_username(%{username: username}), do: username
  defp sender_username(_), do: "unknown"

  defp avatar_initial(user) do
    user
    |> sender_username()
    |> String.first()
    |> Kernel.||("?")
    |> String.upcase()
  end

  defp format_message_body(message, current_user) do
    MessageFormatter.format(message.body, current_username: current_user.username)
  end
end
