defmodule FreechatWeb.ChatLive.Uploads do
  @moduledoc """
  Image upload lifecycle and message submission helpers for `FreechatWeb.ChatLive`.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 2, update: 3]

  import Phoenix.LiveView,
    only: [cancel_upload: 3, clear_flash: 2, consume_uploaded_entry: 3, put_flash: 3]

  import FreechatWeb.ComposerComponents, only: [upload_error_message: 2]
  import FreechatWeb.CoreComponents, only: [translate_error: 1]

  alias Ecto.Changeset
  alias Freechat.Chat

  @doc """
  Returns the `allow_upload/3` keyword configuration for `:images`.
  """
  @spec upload_options() :: keyword()
  def upload_options do
    [
      accept: ~w(.png .jpg .jpeg .gif .webp),
      max_entries: 4,
      max_file_size: max_image_upload_bytes(),
      auto_upload: true,
      validator: &validate_upload_entry/1
    ]
  end

  @doc """
  Validates pending image uploads and submits either an image or text message.

  Returns `{:sent, socket, message}`, `{:recover_room, socket, room_id}`, or
  `{:noreply, socket}`.
  """
  def handle_send_submit(socket, room_id, body) do
    socket = prune_consumed_refs(socket)
    upload = socket.assigns.uploads.images

    active_entries =
      active_upload_entries(upload, upload.entries, socket.assigns.consumed_upload_refs)

    active_errors = active_upload_errors(upload, active_entries)

    cond do
      active_errors != [] ->
        {:noreply,
         socket
         |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
         |> put_flash(:error, first_upload_error_message(active_errors, upload.max_file_size))}

      Enum.any?(active_entries, &(not &1.done?)) ->
        {:noreply,
         socket
         |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
         |> put_flash(:error, "Images are still uploading. Please wait a moment.")}

      active_entries != [] ->
        send_image_message(socket, room_id, body, active_entries)

      String.trim(body) != "" ->
        send_text_message(socket, room_id, body)

      true ->
        {:noreply, socket}
    end
  end

  @doc """
  Cancels a live upload entry matching `ref`, ignoring dead or already-consumed refs.
  """
  def safe_cancel(socket, ref) do
    socket = prune_consumed_refs(socket)

    if String.valid?(ref) and cancellable_upload_entry?(socket, ref) do
      cancel_upload(socket, :images, ref)
    else
      socket
    end
  end

  @doc """
  Cancels all live pending upload entries and marks dead upload channel refs as consumed.
  """
  def cancel_pending(socket) do
    socket = prune_consumed_refs(socket)
    consumed_refs = socket.assigns.consumed_upload_refs

    case get_in(socket.assigns, [:uploads, :images]) do
      %{entries: entries} = upload ->
        {dead_entries, live_entries} =
          Enum.split_with(entries, &dead_upload_channel?(upload, &1))

        socket = mark_dead_entries_consumed(socket, consumed_refs, dead_entries)

        live_entries
        |> Enum.filter(&cancellable_entry?(upload, &1, consumed_refs))
        |> Enum.reduce(socket, fn entry, acc -> cancel_upload(acc, :images, entry.ref) end)

      _ ->
        socket
    end
  end

  @doc """
  Drops entries from `:consumed_upload_refs` that are no longer present in `uploads.images`.
  """
  def prune_consumed_refs(socket) do
    case get_in(socket.assigns, [:uploads, :images]) do
      %{entries: entries} ->
        pruned = prune_consumed_set(socket.assigns.consumed_upload_refs, entries)
        assign(socket, :consumed_upload_refs, pruned)

      _ ->
        socket
    end
  end

  defp send_text_message(socket, room_id, body) do
    scope = socket.assigns.current_scope
    reply_to_id = socket.assigns.replying_to && socket.assigns.replying_to.id
    opts = maybe_put_opt([], :reply_to_id, reply_to_id)

    Chat.send_message(scope, room_id, body, :web, opts)
    |> handle_send_result(socket, room_id, body, [])
  end

  defp send_image_message(socket, room_id, body, active_entries) do
    scope = socket.assigns.current_scope
    reply_to_id = socket.assigns.replying_to && socket.assigns.replying_to.id
    loader = fn -> read_postponed_attachments(socket, active_entries) end

    opts =
      [attachments: loader, attachment_count: length(active_entries)]
      |> maybe_put_opt(:reply_to_id, reply_to_id)

    Chat.send_message(scope, room_id, body, :web, opts)
    |> handle_send_result(socket, room_id, body, active_entries)
  end

  defp handle_send_result({:ok, message}, socket, _room_id, _body, image_entries) do
    socket =
      socket
      |> consume_image_entries(image_entries)
      |> clear_flash(:error)
      |> assign(:replying_to, nil)
      |> assign(:message_form, to_form(%{"body" => ""}, as: "message"))
      |> update(:composer_reset_seq, &(&1 + 1))

    {:sent, socket, message}
  end

  defp handle_send_result({:error, reason}, socket, room_id, body, image_entries) do
    handle_send_error(reason, socket, room_id, body, image_entries)
  end

  defp handle_send_error(:invalid_reply_target, socket, _room_id, body, _image_entries) do
    {:noreply,
     socket
     |> assign(:replying_to, nil)
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, "The message you were replying to was deleted.")}
  end

  defp handle_send_error(:rate_limited, socket, _room_id, body, image_entries) do
    msg =
      if image_entries != [] do
        "You are uploading images too fast. Slow down a moment."
      else
        "You are sending messages too fast. Slow down a moment."
      end

    {:noreply,
     socket
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, msg)}
  end

  defp handle_send_error(reason, socket, room_id, _body, _image_entries)
       when reason in [:not_found, :unauthorized] do
    {:recover_room, socket, room_id}
  end

  defp handle_send_error(%Changeset{} = changeset, socket, _room_id, body, _image_entries) do
    {:noreply,
     socket
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, format_changeset_errors(changeset))}
  end

  defp handle_send_error(reason, socket, _room_id, body, image_entries) do
    socket = consume_image_entries(socket, image_entries)

    {:noreply,
     socket
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, send_error_message(reason))}
  end

  defp read_postponed_attachments(socket, entries) do
    upload = socket.assigns.uploads.images
    results = Enum.map(entries, &read_postponed_entry(socket, upload, &1))

    case {results, Enum.find(results, &match?({:error, _}, &1))} do
      {[], _} -> {:error, :invalid_image}
      {_, {:error, reason}} -> {:error, reason}
      {_, nil} -> {:ok, Enum.map(results, fn {:ok, att} -> att end)}
    end
  end

  defp read_postponed_entry(socket, upload, entry) do
    if live_upload_entry?(upload, entry) do
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        read_uploaded_file(path, entry.client_name)
      end)
    else
      {:error, :invalid_image}
    end
  end

  defp read_uploaded_file(path, client_name) do
    case File.read(path) do
      {:ok, bytes} ->
        {:postpone, {:ok, %{filename: safe_client_name(client_name), data: bytes}}}

      {:error, _reason} ->
        {:postpone, {:error, :invalid_image}}
    end
  end

  defp consume_image_entries(socket, []), do: socket

  defp consume_image_entries(socket, entries) do
    upload = socket.assigns.uploads.images

    consumed_refs =
      Enum.reduce(entries, socket.assigns.consumed_upload_refs, fn entry, acc ->
        consume_single_entry(socket, upload, entry, acc)
      end)

    assign(socket, :consumed_upload_refs, prune_consumed_set(consumed_refs, upload.entries))
  end

  defp consume_single_entry(socket, upload, entry, consumed_refs) do
    if not consumed_upload_entry?(entry, consumed_refs) and live_upload_entry?(upload, entry) do
      _ = consume_uploaded_entry(socket, entry, fn _meta -> {:ok, :consumed} end)
    end

    MapSet.put(consumed_refs, upload_entry_key(entry))
  end

  defp mark_dead_entries_consumed(socket, _consumed_refs, []), do: socket

  defp mark_dead_entries_consumed(socket, consumed_refs, dead_entries) do
    updated_refs =
      Enum.reduce(dead_entries, consumed_refs, fn entry, acc ->
        MapSet.put(acc, upload_entry_key(entry))
      end)

    assign(socket, :consumed_upload_refs, updated_refs)
  end

  defp active_upload_errors(%{errors: errors, ref: upload_ref}, active_entries) do
    active_refs = MapSet.new(active_entries, & &1.ref)

    Enum.filter(errors, fn {ref, _reason} ->
      ref == upload_ref or MapSet.member?(active_refs, ref)
    end)
  end

  defp active_upload_errors(_upload, _active_entries), do: []

  defp first_upload_error_message([{_ref, reason} | _], max_size) do
    upload_error_message(reason, max_size)
  end

  defp first_upload_error_message(_errors, _max_size), do: "Invalid image upload."

  defp send_error_message(:unsupported_format),
    do: "Unsupported image format. Only PNG, JPEG, GIF, and WebP images are allowed."

  defp send_error_message(:dimensions_too_large),
    do: "Image dimensions are too large (max 4096×4096 pixels)."

  defp send_error_message(:too_many_frames),
    do: "Animated image has too many frames (max 300)."

  defp send_error_message(:invalid_image),
    do: "The uploaded file is not a valid or readable image."

  defp send_error_message(:too_large),
    do: "Image exceeds the maximum upload size."

  defp send_error_message(:empty),
    do: "Image file is empty and cannot be uploaded."

  defp send_error_message(:too_many_attachments),
    do: "You can attach up to 4 images per message."

  defp send_error_message(:invalid_attachment),
    do: "Invalid image attachment."

  defp send_error_message(_reason),
    do: "Could not send message."

  defp safe_client_name(name) when is_binary(name) do
    if String.valid?(name) and String.trim(name) != "", do: name, else: "image"
  end

  defp safe_client_name(_name), do: "image"

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, _key, []), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp max_image_upload_bytes do
    case Application.get_env(:freechat, :max_image_upload_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> 5_000_000
    end
  end

  defp validate_upload_entry(%{client_size: size}) when is_integer(size) and size > 0, do: :ok
  defp validate_upload_entry(_entry), do: {:error, :empty}

  defp upload_entry_key(entry), do: {entry.ref, entry.uuid}

  defp consumed_upload_entry?(entry, consumed_refs) do
    MapSet.member?(consumed_refs, upload_entry_key(entry))
  end

  defp prune_consumed_set(consumed_refs, entries) do
    if MapSet.size(consumed_refs) == 0 do
      consumed_refs
    else
      current_keys = MapSet.new(entries, &upload_entry_key/1)
      MapSet.intersection(consumed_refs, current_keys)
    end
  end

  defp active_upload_entries(upload, entries, consumed_refs) do
    Enum.reject(entries, fn entry ->
      entry.cancelled? or consumed_upload_entry?(entry, consumed_refs) or
        dead_upload_channel?(upload, entry)
    end)
  end

  defp live_upload_entry?(upload, entry) do
    entry.done? and not entry.cancelled? and
      case Map.get(upload.entry_refs_to_pids, entry.ref) do
        pid when is_pid(pid) -> node(pid) == node() and Process.alive?(pid)
        _ -> false
      end
  end

  defp dead_upload_channel?(upload, entry) do
    case Map.get(upload.entry_refs_to_pids, entry.ref) do
      pid when is_pid(pid) -> node(pid) == node() and not Process.alive?(pid)
      _ -> false
    end
  end

  defp cancellable_entry?(upload, entry, consumed_refs) do
    not entry.cancelled? and
      not consumed_upload_entry?(entry, consumed_refs) and
      not dead_upload_channel?(upload, entry)
  end

  defp cancellable_upload_entry?(socket, ref) do
    consumed_refs = socket.assigns.consumed_upload_refs

    case get_in(socket.assigns, [:uploads, :images]) do
      %{entries: entries} = upload ->
        Enum.any?(entries, fn entry ->
          entry.ref === ref and cancellable_entry?(upload, entry, consumed_refs)
        end)

      _ ->
        false
    end
  end

  defp format_changeset_errors(changeset) do
    changeset
    |> Changeset.traverse_errors(&translate_error/1)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field}: #{Enum.join(errs, ", ")}" end)
  end
end
