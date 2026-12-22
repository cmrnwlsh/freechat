defmodule FreechatWeb.ChatLive.MessageActions do
  @moduledoc """
  Message pagination, editing, two-step deletion, replies, reactions, lightbox,
  and stream overlay refresh helpers for `FreechatWeb.ChatLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [put_flash: 3, stream_delete_by_dom_id: 3, stream_insert: 4]
  import FreechatWeb.MessageComponents, only: [can_delete_message?: 3]

  alias Freechat.Chat
  alias Freechat.Chat.Message
  alias Freechat.Chat.MessageAttachment
  alias FreechatWeb.ProfileSync

  @doc """
  Loads an older page of messages into the `:messages` stream and updates cursor assigns.
  """
  def load_older_messages(
        socket,
        scope,
        room_id,
        before_id,
        before_inserted_at,
        page_limit,
        recover_fn
      ) do
    opts = [limit: page_limit, before_id: before_id, before_inserted_at: before_inserted_at]

    case Chat.list_messages_page(scope, room_id, opts) do
      {:ok, %{messages: older, has_more?: has_more?}} ->
        first_older = List.first(older)
        next_oldest = (first_older && first_older.id) || before_id
        next_oldest_at = (first_older && first_older.inserted_at) || before_inserted_at

        older
        |> Enum.reverse()
        |> Enum.reduce(socket, fn msg, acc -> stream_insert(acc, :messages, msg, at: 0) end)
        |> ProfileSync.merge_messages(older)
        |> assign(:has_more_messages, has_more?)
        |> assign(:oldest_message_id, next_oldest)
        |> assign(:oldest_message_inserted_at, next_oldest_at)

      {:error, _reason} ->
        recover_fn.(socket, room_id)
    end
  end

  @doc """
  Enters inline edit mode for a message authored by the current user.
  """
  def start_edit(socket, message_id, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id) and String.valid?(message_id),
         {:ok, %Message{room_id: ^active_room_id, user_id: uid} = msg}
         when uid == scope.user.id <- Chat.get_message(scope, message_id) do
      socket
      |> clear_confirming_delete(scope)
      |> ProfileSync.merge_message(msg)
      |> assign(:editing_message, msg)
      |> assign(:edit_form, to_form(%{"body" => msg.body}, as: "edit"))
    else
      {:error, :unauthorized} ->
        maybe_recover_room(socket, scope, active_room_id, recover_fn)

      _ ->
        socket
    end
  end

  @doc """
  Cancels inline message editing.
  """
  def cancel_edit(socket) do
    assign(socket, editing_message: nil, edit_form: to_form(%{"body" => ""}, as: "edit"))
  end

  @doc """
  Saves an edited message body and updates the stream and reply preview.
  """
  def save_edit(socket, message_id, body, recover_fn) do
    scope = socket.assigns.current_scope

    case Chat.edit_message(scope, message_id, body) do
      {:ok, updated} ->
        socket
        |> ProfileSync.merge_message(updated)
        |> maybe_update_replying_to(updated)
        |> stream_insert(:messages, updated, update_only: true)
        |> cancel_edit()

      {:error, :unauthorized} ->
        recover_fn.(socket, socket.assigns.active_room_id)

      {:error, _reason} ->
        put_flash(socket, :error, "Could not update message.")
    end
  end

  @doc """
  Opens the two-step delete confirmation banner for a deletable message.
  """
  def request_delete(socket, message_id, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id),
         true <- can_delete_message?(msg, scope.user, socket.assigns.active_entry) do
      socket
      |> ProfileSync.merge_message(msg)
      |> set_confirming_delete(scope, msg.id)
    else
      {:error, :unauthorized} ->
        maybe_recover_room(socket, scope, active_room_id, recover_fn)

      _ ->
        socket
    end
  end

  @doc """
  Cancels an open two-step delete confirmation banner.
  """
  def cancel_delete(socket, recover_fn) do
    scope = socket.assigns.current_scope
    prev_id = socket.assigns.confirming_delete_message_id

    socket
    |> assign(:confirming_delete_message_id, nil)
    |> refresh_stream_messages_or_recover(scope, [prev_id], recover_fn)
  end

  @doc """
  Executes a confirmed message deletion.

  Returns `{:deleted, socket, deleted_id}` when the message is deleted from the
  database, or `{:noreply, socket}` otherwise.
  """
  def confirm_delete(socket, message_id, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    if is_binary(active_room_id) and socket.assigns.confirming_delete_message_id == message_id do
      execute_confirmed_delete(socket, scope, active_room_id, message_id, recover_fn)
    else
      {:noreply, socket}
    end
  end

  @doc """
  Sets the active reply target for the composer.
  """
  def start_reply(socket, message_id, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id) and String.valid?(message_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id) do
      socket
      |> clear_confirming_delete(scope)
      |> ProfileSync.merge_message(msg)
      |> assign(:replying_to, msg)
    else
      {:error, :unauthorized} ->
        maybe_recover_room(socket, scope, active_room_id, recover_fn)

      _ ->
        socket
    end
  end

  @doc """
  Toggles the reaction picker popover on `message_id`.
  """
  def toggle_reaction_picker(socket, message_id, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    if socket.assigns.reaction_picker_message_id == message_id do
      set_reaction_picker(socket, scope, nil, recover_fn)
    else
      open_reaction_picker(socket, scope, active_room_id, message_id, recover_fn)
    end
  end

  @doc """
  Closes any open reaction picker popover.
  """
  def close_reaction_picker(socket, recover_fn) do
    set_reaction_picker(socket, socket.assigns.current_scope, nil, recover_fn)
  end

  @doc """
  Toggles an emoji reaction on `message_id`.
  """
  def toggle_reaction(socket, message_id, emoji, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id) do
      socket
      |> ProfileSync.merge_message(msg)
      |> apply_reaction_toggle(scope, message_id, emoji, recover_fn)
    else
      {:error, :unauthorized} ->
        maybe_recover_room(socket, scope, active_room_id, recover_fn)

      _ ->
        socket
    end
  end

  @doc """
  Opens the image lightbox for an attachment belonging to the active room.
  """
  def open_lightbox(socket, message_id, attachment_id, recover_fn) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id),
         %MessageAttachment{} = att <- Enum.find(msg.attachments, &(&1.id == attachment_id)) do
      prev_picker_id = socket.assigns.reaction_picker_message_id
      prev_confirm_id = socket.assigns.confirming_delete_message_id

      socket
      |> ProfileSync.merge_message(msg)
      |> assign(
        modal: nil,
        mobile_drawer: nil,
        reaction_picker_message_id: nil,
        confirming_delete_message_id: nil,
        lightbox_attachment: %{message_id: msg.id, room_id: msg.room_id, attachment: att}
      )
      |> refresh_stream_messages(scope, [prev_picker_id, prev_confirm_id])
    else
      {:error, :unauthorized} ->
        maybe_recover_room(socket, scope, active_room_id, recover_fn)

      _ ->
        socket
    end
  end

  @doc """
  Clears any open delete-confirmation banner and refreshes its streamed message.
  """
  def clear_confirming_delete(%{assigns: %{confirming_delete_message_id: nil}} = socket, _scope),
    do: socket

  def clear_confirming_delete(socket, scope) do
    prev_id = socket.assigns.confirming_delete_message_id

    socket
    |> assign(:confirming_delete_message_id, nil)
    |> refresh_stream_message(scope, prev_id)
  end

  @doc """
  Dismisses the unread divider banner and refreshes its streamed message.
  """
  def dismiss_unread_divider(%{assigns: %{unread_divider_message_id: nil}} = socket, _scope) do
    socket
  end

  def dismiss_unread_divider(socket, scope) do
    old_id = socket.assigns.unread_divider_message_id

    socket
    |> assign(:unread_divider_message_id, nil)
    |> refresh_stream_message(scope, old_id)
  end

  @doc """
  Clears active stream overlays (reaction picker, delete confirmation) and
  recovers room state if membership was revoked.
  """
  def dismiss_stream_overlays_or_recover(socket, scope, recover_fn) do
    prev_picker_id = socket.assigns.reaction_picker_message_id
    prev_confirm_id = socket.assigns.confirming_delete_message_id

    socket
    |> assign(reaction_picker_message_id: nil, confirming_delete_message_id: nil)
    |> reduce_refresh_or_recover(scope, [prev_picker_id, prev_confirm_id], recover_fn)
  end

  @doc """
  Refreshes the specified streamed message IDs, recovering if room access was revoked.
  """
  def refresh_stream_messages_or_recover(socket, scope, message_ids, recover_fn) do
    case reduce_refresh_or_recover(socket, scope, message_ids, recover_fn) do
      {:ok, next_socket} -> next_socket
      {:recovered, next_socket} -> next_socket
    end
  end

  @doc """
  Updates `:replying_to` if it matches the edited `message`.
  """
  def maybe_update_replying_to(
        %{assigns: %{replying_to: %{id: id}}} = socket,
        %{id: id} = message
      ) do
    assign(socket, :replying_to, message)
  end

  def maybe_update_replying_to(socket, _message), do: socket

  @doc """
  Clears all socket assigns referencing a deleted message ID.
  """
  def clear_deleted_message_refs(socket, deleted_id) do
    socket
    |> maybe_clear_assign(:replying_to, deleted_id)
    |> maybe_clear_editing(deleted_id)
    |> maybe_clear_id_assign(:reaction_picker_message_id, deleted_id)
    |> maybe_clear_id_assign(:confirming_delete_message_id, deleted_id)
    |> maybe_clear_id_assign(:unread_divider_message_id, deleted_id)
    |> maybe_clear_lightbox(deleted_id)
  end

  defp open_reaction_picker(socket, scope, active_room_id, message_id, recover_fn) do
    case Chat.get_message(scope, message_id) do
      {:ok, %Message{room_id: ^active_room_id} = msg} when is_binary(active_room_id) ->
        socket
        |> ProfileSync.merge_message(msg)
        |> set_reaction_picker(scope, message_id, recover_fn)

      {:error, :unauthorized} when is_binary(active_room_id) ->
        maybe_recover_room(socket, scope, active_room_id, recover_fn)

      _ ->
        socket
    end
  end

  defp execute_confirmed_delete(socket, scope, active_room_id, message_id, recover_fn) do
    case Chat.get_message(scope, message_id) do
      {:ok, %Message{room_id: ^active_room_id} = msg} ->
        socket
        |> ProfileSync.merge_message(msg)
        |> do_delete_message(scope, active_room_id, message_id, recover_fn)

      {:error, :not_found} ->
        {:noreply,
         socket
         |> clear_deleted_message_refs(message_id)
         |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")}

      {:error, :unauthorized} ->
        {:noreply, recover_fn.(socket, active_room_id)}

      _ ->
        {:noreply, clear_confirming_delete(socket, scope)}
    end
  end

  defp do_delete_message(socket, scope, active_room_id, message_id, recover_fn) do
    case Chat.delete_message(scope, message_id) do
      {:ok, %{id: id}} ->
        next =
          socket
          |> clear_deleted_message_refs(id)
          |> stream_delete_by_dom_id(:messages, "messages-#{id}")

        {:deleted, next, id}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> clear_deleted_message_refs(message_id)
         |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")}

      {:error, :unauthorized} ->
        {:noreply, recover_fn.(socket, active_room_id)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> clear_confirming_delete(scope)
         |> put_flash(:error, "Could not delete message.")}
    end
  end

  defp apply_reaction_toggle(socket, scope, message_id, emoji, recover_fn) do
    case Chat.toggle_reaction(scope, message_id, emoji) do
      {:ok, updated_msg, _action} ->
        prev_picker_id = socket.assigns.reaction_picker_message_id

        socket
        |> ProfileSync.merge_message(updated_msg)
        |> assign(:reaction_picker_message_id, nil)
        |> maybe_refresh_other_picker(scope, prev_picker_id, updated_msg.id)
        |> stream_insert(:messages, updated_msg, update_only: true)

      {:error, :rate_limited} ->
        put_flash(socket, :error, "You are reacting too fast. Slow down a moment.")

      {:error, :too_many_reactions} ->
        put_flash(socket, :error, "Maximum number of unique reactions reached on this message.")

      {:error, :unauthorized} ->
        recover_fn.(socket, socket.assigns.active_room_id)

      {:error, _reason} ->
        socket
    end
  end

  defp set_reaction_picker(socket, scope, nil, recover_fn) do
    prev_id = socket.assigns.reaction_picker_message_id

    if is_nil(prev_id) do
      socket
    else
      socket
      |> assign(:reaction_picker_message_id, nil)
      |> refresh_stream_messages_or_recover(scope, [prev_id], recover_fn)
    end
  end

  defp set_reaction_picker(socket, scope, next_id, _recover_fn) do
    prev_picker_id = socket.assigns.reaction_picker_message_id
    prev_confirm_id = socket.assigns.confirming_delete_message_id

    if prev_picker_id == next_id and is_nil(prev_confirm_id) do
      socket
    else
      socket
      |> assign(:reaction_picker_message_id, next_id)
      |> assign(:confirming_delete_message_id, nil)
      |> refresh_stream_messages(scope, [prev_picker_id, prev_confirm_id, next_id])
    end
  end

  defp set_confirming_delete(socket, scope, message_id) do
    prev_confirm_id = socket.assigns.confirming_delete_message_id
    prev_picker_id = socket.assigns.reaction_picker_message_id

    if prev_confirm_id == message_id and is_nil(prev_picker_id) do
      socket
    else
      socket
      |> assign(:confirming_delete_message_id, message_id)
      |> assign(:reaction_picker_message_id, nil)
      |> refresh_stream_messages(scope, [prev_confirm_id, prev_picker_id, message_id])
    end
  end

  defp maybe_refresh_other_picker(socket, _scope, nil, _updated_id), do: socket
  defp maybe_refresh_other_picker(socket, _scope, id, id), do: socket

  defp maybe_refresh_other_picker(socket, scope, prev_id, _updated_id) do
    refresh_stream_message(socket, scope, prev_id)
  end

  defp refresh_stream_messages(socket, scope, message_ids) do
    message_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce(socket, fn id, acc -> refresh_stream_message(acc, scope, id) end)
  end

  defp reduce_refresh_or_recover(socket, scope, message_ids, recover_fn) do
    message_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, socket}, fn id, {:ok, acc} ->
      case refresh_or_recover_step(acc, scope, id, recover_fn) do
        {:ok, next_socket} -> {:cont, {:ok, next_socket}}
        {:recovered, next_socket} -> {:halt, {:recovered, next_socket}}
      end
    end)
  end

  defp refresh_or_recover_step(socket, scope, message_id, recover_fn) do
    active_room_id = socket.assigns.active_room_id

    case Chat.get_message(scope, message_id) do
      {:ok, %{room_id: ^active_room_id} = message} when is_binary(active_room_id) ->
        {:ok,
         socket
         |> ProfileSync.merge_message(message)
         |> stream_insert(:messages, message, update_only: true)}

      {:error, :not_found} ->
        {:ok,
         socket
         |> clear_deleted_message_refs(message_id)
         |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")}

      {:error, :unauthorized} when is_binary(active_room_id) ->
        {:recovered, recover_fn.(socket, active_room_id)}

      _ ->
        {:ok, socket}
    end
  end

  defp refresh_stream_message(socket, _scope, nil), do: socket

  defp refresh_stream_message(socket, scope, message_id) do
    case Chat.get_message(scope, message_id) do
      {:ok, %{room_id: room_id} = message} when room_id == socket.assigns.active_room_id ->
        socket
        |> ProfileSync.merge_message(message)
        |> stream_insert(:messages, message, update_only: true)

      {:error, :not_found} ->
        socket
        |> clear_deleted_message_refs(message_id)
        |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")

      _ ->
        socket
    end
  end

  defp maybe_recover_room(socket, scope, active_room_id, recover_fn)
       when is_binary(active_room_id) do
    case Chat.get_member_room(scope, active_room_id) do
      {:ok, _room} -> socket
      {:error, _reason} -> recover_fn.(socket, active_room_id)
    end
  end

  defp maybe_recover_room(socket, _scope, _active_room_id, _recover_fn), do: socket

  defp maybe_clear_lightbox(
         %{assigns: %{lightbox_attachment: %{message_id: deleted_id}}} = socket,
         deleted_id
       ) do
    assign(socket, :lightbox_attachment, nil)
  end

  defp maybe_clear_lightbox(socket, _deleted_id), do: socket

  defp maybe_clear_assign(socket, key, deleted_id) do
    case Map.get(socket.assigns, key) do
      %{id: ^deleted_id} -> assign(socket, key, nil)
      _ -> socket
    end
  end

  defp maybe_clear_editing(%{assigns: %{editing_message: %{id: deleted_id}}} = socket, deleted_id) do
    cancel_edit(socket)
  end

  defp maybe_clear_editing(socket, _deleted_id), do: socket

  defp maybe_clear_id_assign(socket, key, deleted_id) do
    if Map.get(socket.assigns, key) == deleted_id do
      assign(socket, key, nil)
    else
      socket
    end
  end
end
