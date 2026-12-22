defmodule FreechatWeb.ComposerComponents do
  @moduledoc """
  Composer components for `FreechatWeb.ChatLive`, including typing indicators,
  reply and edit banners, image upload preview strips, `@username` mention
  autocomplete popovers, and the auto-growing `<textarea>` message composer.
  """

  use FreechatWeb, :html

  alias FreechatWeb.MessageComponents
  alias Phoenix.HTML.Form

  attr :active_entry, :map, default: nil
  attr :typing_users, :map, required: true
  attr :replying_to, :map, default: nil
  attr :editing_message, :map, default: nil
  attr :edit_form, :any, required: true
  attr :message_form, :any, required: true
  attr :mention_candidates_json, :string, default: "[]"
  attr :composer_reset_seq, :integer, default: 0
  attr :image_upload, :any, default: nil
  attr :consumed_upload_refs, :any, default: nil

  def chat_composer(assigns) do
    ~H"""
    <footer
      id="chat-composer"
      class="shrink-0 border-t border-zinc-800/90 bg-zinc-900/40 px-3 sm:px-6 pt-3 pb-safe space-y-2"
    >
      <.typing_indicator typing_users={@typing_users} />
      <.reply_banner :if={@replying_to} replying_to={@replying_to} />
      <.edit_message_banner
        :if={@editing_message}
        editing_message={@editing_message}
        edit_form={@edit_form}
      />
      <.upload_preview_strip
        :if={@image_upload}
        upload={@image_upload}
        consumed_refs={@consumed_upload_refs}
      />
      <.message_composer_form
        message_form={@message_form}
        active_entry={@active_entry}
        mention_candidates_json={@mention_candidates_json}
        composer_reset_seq={@composer_reset_seq}
        image_upload={@image_upload}
      />
    </footer>
    """
  end

  attr :typing_users, :map, required: true

  def typing_indicator(assigns) do
    ~H"""
    <div
      :if={map_size(@typing_users) > 0}
      id="typing-indicator"
      class="text-xs text-emerald-400 font-mono"
    >
      {format_typing_users(@typing_users)}
    </div>
    """
  end

  attr :replying_to, :map, required: true

  def reply_banner(assigns) do
    ~H"""
    <div
      id="reply-banner"
      class={[
        "flex items-center justify-between gap-2 rounded-xl",
        "border border-indigo-500/30 bg-indigo-950/25 px-3 py-2 text-xs"
      ]}
    >
      <div class="flex items-start gap-2 min-w-0 flex-1">
        <.icon name="hero-arrow-uturn-left-mini" class="mt-0.5 size-3.5 text-indigo-400 shrink-0" />
        <div class="min-w-0 flex-1">
          <p class="font-semibold text-indigo-300 truncate">
            Replying to {MessageComponents.sender_name(@replying_to.user)}
          </p>
          <p class="text-zinc-400 truncate">
            {MessageComponents.reply_preview_text(@replying_to)}
          </p>
        </div>
      </div>

      <button
        type="button"
        id="cancel-reply-btn"
        phx-click="cancel_reply"
        title="Cancel reply (Esc)"
        aria-label="Cancel reply"
        class={[
          "inline-flex items-center justify-center min-h-9 min-w-9 rounded-lg p-1.5",
          "text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer shrink-0"
        ]}
      >
        <.icon name="hero-x-mark-mini" class="size-4" />
      </button>
    </div>
    """
  end

  attr :editing_message, :map, required: true
  attr :edit_form, :any, required: true

  def edit_message_banner(assigns) do
    ~H"""
    <div
      id="edit-message-banner"
      class="rounded-xl border border-indigo-500/30 bg-indigo-950/25 p-3 space-y-2"
    >
      <div class="flex items-center justify-between gap-2 text-xs text-indigo-300">
        <span>Editing message</span>
        <button
          type="button"
          id="cancel-edit-btn"
          phx-click="cancel_edit_message"
          class={[
            "inline-flex items-center justify-center min-h-9 min-w-9 rounded-lg px-2",
            "text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer shrink-0"
          ]}
        >
          Cancel
        </button>
      </div>
      <.form
        for={@edit_form}
        id="edit-message-form"
        phx-submit="save_edit_message"
        class="flex items-end gap-2"
      >
        <textarea
          id={@edit_form[:body].id}
          name={@edit_form[:body].name}
          rows="1"
          autocomplete="off"
          enterkeyhint="done"
          phx-hook="Composer"
          data-composer-mode="edit"
          data-edit-id={@editing_message.id}
          data-cancel-event="cancel_edit_message"
          aria-label="Edit message"
          class={[
            "flex-1 min-w-0 resize-none max-h-40 overflow-y-auto chat-scroll",
            "rounded-lg border border-zinc-700 bg-zinc-900",
            "px-3 py-1.5 text-sm leading-5 text-zinc-100",
            "focus:border-indigo-500 focus:outline-none focus:ring-1 focus:ring-indigo-500"
          ]}
        >{Form.normalize_value("textarea", @edit_form[:body].value)}</textarea>
        <.button type="submit" class="shrink-0">Save</.button>
      </.form>
    </div>
    """
  end

  attr :upload, :any, required: true
  attr :consumed_refs, :any, default: nil

  def upload_preview_strip(assigns) do
    consumed_refs = assigns.consumed_refs

    active_entries =
      Enum.reject(assigns.upload.entries, fn entry ->
        entry.cancelled? or entry_consumed?(entry, consumed_refs) or
          dead_upload_channel?(assigns.upload, entry)
      end)

    upload_level_errors = upload_errors(assigns.upload)

    assigns =
      assigns
      |> assign(:active_entries, active_entries)
      |> assign(:upload_level_errors, upload_level_errors)

    ~H"""
    <div
      :if={@active_entries != [] or @upload_level_errors != []}
      id="upload-preview-strip"
      data-role="upload-preview-strip"
      class="space-y-2"
    >
      <div
        :for={err <- @upload_level_errors}
        data-role="upload-error"
        role="alert"
        class={[
          "flex items-center gap-2 rounded-xl border border-rose-500/40",
          "bg-rose-950/40 px-3 py-2 text-xs text-rose-200"
        ]}
      >
        <.icon name="hero-exclamation-circle-mini" class="size-4 text-rose-400 shrink-0" />
        <span>{upload_error_message(err, @upload.max_file_size)}</span>
      </div>

      <div :if={@active_entries != []} class="flex flex-wrap gap-2">
        <div
          :for={entry <- @active_entries}
          id={"upload-entry-#{entry.ref}"}
          data-role="upload-entry"
          class={[
            "flex items-center gap-2.5 rounded-xl border border-zinc-800",
            "bg-zinc-900/90 p-2 max-w-full sm:max-w-xs"
          ]}
        >
          <.live_img_preview
            entry={entry}
            class="size-12 rounded-lg object-cover border border-zinc-800 bg-zinc-950 shrink-0"
          />

          <div class="min-w-0 flex-1 space-y-1">
            <p class="truncate text-xs font-medium text-zinc-200" title={entry.client_name}>
              {entry.client_name}
            </p>

            <div class="flex items-center gap-2">
              <div class="h-1.5 flex-1 overflow-hidden rounded-full bg-zinc-800">
                <div
                  class="h-full rounded-full bg-indigo-500 transition-all"
                  style={"width: #{entry.progress}%"}
                />
              </div>
              <span class="font-mono text-[10px] text-zinc-400 tabular-nums shrink-0">
                {entry.progress}%
              </span>
            </div>

            <p
              :for={err <- upload_errors(@upload, entry)}
              data-role="upload-entry-error"
              role="alert"
              class="text-[11px] text-rose-300 leading-tight"
            >
              {upload_error_message(err, @upload.max_file_size)}
            </p>
          </div>

          <button
            type="button"
            id={"cancel-upload-#{entry.ref}"}
            phx-click="cancel_upload"
            phx-value-ref={entry.ref}
            aria-label={"Remove #{entry.client_name}"}
            title="Remove image"
            class={[
              "inline-flex items-center justify-center min-h-9 min-w-9 rounded-lg",
              "border border-zinc-800 bg-zinc-950/70 p-1.5 text-zinc-400",
              "hover:border-zinc-700 hover:bg-zinc-800 hover:text-white",
              "transition-colors cursor-pointer shrink-0"
            ]}
          >
            <.icon name="hero-x-mark-mini" class="size-4" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, default: "mention-autocomplete"

  def mention_popover(assigns) do
    ~H"""
    <div
      id={@id}
      data-role="mention-popover"
      role="listbox"
      aria-label="Mention suggestions"
      phx-update="ignore"
      hidden
      class={[
        "absolute bottom-full left-0 right-0 z-30 mb-2 max-h-60 overflow-y-auto chat-scroll",
        "rounded-xl border border-zinc-700/90 bg-zinc-900/95 p-1 shadow-2xl backdrop-blur"
      ]}
    >
    </div>
    """
  end

  attr :message_form, :any, required: true
  attr :active_entry, :map, default: nil
  attr :mention_candidates_json, :string, default: "[]"
  attr :composer_reset_seq, :integer, default: 0
  attr :image_upload, :any, default: nil

  def message_composer_form(assigns) do
    ~H"""
    <div class="relative">
      <.mention_popover />

      <.form
        for={@message_form}
        id="message-form"
        phx-submit="send_message"
        phx-change="typing"
        class="flex items-end gap-2 sm:gap-3"
      >
        <div :if={@image_upload} class="shrink-0">
          <.live_file_input upload={@image_upload} class="sr-only" />
          <label
            for={@image_upload.ref}
            id="attach-image-btn"
            aria-label="Attach images"
            title="Attach images (PNG, JPEG, GIF, WebP — max 4)"
            class={[
              "inline-flex items-center justify-center min-h-9 min-w-9 h-10 w-10 rounded-xl",
              "border border-zinc-700/80 bg-zinc-900 text-zinc-300",
              "hover:border-indigo-500/60 hover:bg-zinc-800 hover:text-white",
              "transition-colors cursor-pointer"
            ]}
          >
            <.icon name="hero-photo-mini" class="size-5" />
          </label>
        </div>

        <textarea
          id={@message_form[:body].id}
          name={@message_form[:body].name}
          rows="1"
          placeholder={"Message #{@active_entry && @active_entry.label}"}
          autocomplete="off"
          autofocus
          enterkeyhint="send"
          phx-debounce="250"
          phx-hook="Composer"
          data-composer-mode="message"
          data-upload-name={@image_upload && @image_upload.name}
          data-mention-popover="mention-autocomplete"
          data-mention-candidates={@mention_candidates_json}
          data-reset-seq={@composer_reset_seq}
          aria-label={"Message #{@active_entry && @active_entry.label}"}
          aria-controls="mention-autocomplete"
          aria-expanded="false"
          class={[
            "flex-1 min-w-0 resize-none max-h-40 overflow-y-auto chat-scroll",
            "rounded-xl border border-zinc-700/80 bg-zinc-900",
            "px-4 py-2.5 text-sm leading-5 text-zinc-100 placeholder-zinc-500",
            "focus:border-indigo-500 focus:outline-none focus:ring-1 focus:ring-indigo-500"
          ]}
        >{Form.normalize_value("textarea", @message_form[:body].value)}</textarea>

        <.button type="submit" phx-disable-with="Sending..." class="shrink-0 min-h-10">
          <.icon name="hero-paper-airplane-mini" class="size-4" />
          <span>Send</span>
        </.button>
      </.form>
    </div>
    """
  end

  @doc """
  Maps LiveView upload error atoms to user-facing messages.
  """
  def upload_error_message(error, max_file_size \\ 5_000_000)

  def upload_error_message(:too_many_files, _max_file_size) do
    "You can attach up to 4 images per message."
  end

  def upload_error_message(:too_large, max_file_size) do
    "File is too large (max #{format_max_bytes(max_file_size)})."
  end

  def upload_error_message(:not_accepted, _max_file_size) do
    "Unsupported file type. Only PNG, JPEG, GIF, and WebP images are allowed."
  end

  def upload_error_message(:empty, _max_file_size) do
    "Image file is empty and cannot be uploaded."
  end

  def upload_error_message(:external_client_failure, _max_file_size) do
    "Upload failed. Please try again."
  end

  def upload_error_message({:writer_failure, _reason}, _max_file_size) do
    "Could not process upload. Please try again."
  end

  def upload_error_message(_other, _max_file_size) do
    "Invalid image upload."
  end

  defp entry_consumed?(_entry, nil), do: false

  defp entry_consumed?(entry, %MapSet{} = consumed_refs) do
    MapSet.member?(consumed_refs, {entry.ref, entry.uuid}) or
      MapSet.member?(consumed_refs, entry.ref)
  end

  defp entry_consumed?(_entry, _other), do: false

  defp dead_upload_channel?(%{entry_refs_to_pids: refs_to_pids}, entry)
       when is_map(refs_to_pids) do
    case Map.get(refs_to_pids, entry.ref) do
      pid when is_pid(pid) -> node(pid) == node() and not Process.alive?(pid)
      _ -> false
    end
  end

  defp dead_upload_channel?(_upload, _entry), do: false

  defp format_max_bytes(bytes) when is_integer(bytes) and bytes >= 1_000_000 do
    if rem(bytes, 1_000_000) == 0 do
      "#{div(bytes, 1_000_000)} MB"
    else
      "#{Float.round(bytes / 1_000_000, 1)} MB"
    end
  end

  defp format_max_bytes(bytes) when is_integer(bytes) and bytes >= 1_000 do
    "#{div(bytes, 1_000)} KB"
  end

  defp format_max_bytes(bytes) when is_integer(bytes) and bytes > 0, do: "#{bytes} B"
  defp format_max_bytes(_bytes), do: "5 MB"

  defp format_typing_users(typing_users) do
    names =
      typing_users
      |> Map.values()
      |> Enum.map(&"@#{&1.username}")
      |> Enum.sort()

    case names do
      [one] -> "#{one} is typing..."
      [a, b] -> "#{a} and #{b} are typing..."
      many -> "#{Enum.join(Enum.take(many, 2), ", ")} and others are typing..."
    end
  end
end
