defmodule Freechat.TUI.ChatApp.Media do
  @moduledoc """
  Inline image caching, pending prefetch queue management, lightbox viewing, and
  image protocol switching for `Freechat.TUI.ChatApp`.
  """

  alias Freechat.TUI.{ImageCache, MessageTags, Timeline}

  @doc """
  Prefetches attachments for `messages` and queues overflow IDs when in-flight
  slots are saturated.
  """
  def prefetch_and_queue(cache, pending_ids, messages, state) do
    proto = Timeline.effective_image_protocol(state)

    if proto == :off do
      {cache, []}
    else
      next_cache = ImageCache.prefetch_messages(cache, messages, state.scope, protocol: proto)
      overflow = missed_attachment_ids(next_cache, messages)
      next_pending = merge_pending_image_ids(overflow, pending_ids, next_cache.max_entries)
      {next_cache, next_pending}
    end
  end

  @doc """
  Prefetches attachments for older paginated messages when cache capacity remains.
  """
  def maybe_prefetch_older(cache, older, state) do
    proto = Timeline.effective_image_protocol(state)

    if proto != :off and ImageCache.size(cache) < cache.max_entries do
      ImageCache.prefetch_messages(cache, older, state.scope, protocol: proto)
    else
      cache
    end
  end

  @doc """
  Applies a completed image cache result matching the active generation, then
  retries the lightbox image and drains queued prefetches.
  """
  def apply_cache_result(
        %{image_cache: %ImageCache{generation: gen}} = state,
        attachment_id,
        gen,
        result
      ) do
    cache =
      if attachment_present_in_room?(state, attachment_id) do
        ImageCache.put_result(state.image_cache, attachment_id, gen, result)
      else
        ImageCache.delete_many(state.image_cache, [attachment_id])
      end

    cache
    |> maybe_retry_lightbox(state)
    |> drain_pending(state.pending_image_ids, state)
  end

  def apply_cache_result(state, _attachment_id, _generation, _result) do
    {state.image_cache, state.pending_image_ids}
  end

  @doc """
  Processes a monitored image worker `:DOWN` message and drains queued prefetches.
  """
  def apply_cache_down(%{image_cache: %ImageCache{} = image_cache} = state, ref, reason) do
    case ImageCache.handle_down(image_cache, ref, reason) do
      {:ok, attachment_id, cache} ->
        cache =
          if attachment_present_in_room?(state, attachment_id) do
            cache
          else
            ImageCache.delete_many(cache, [attachment_id])
          end

        cache
        |> maybe_retry_lightbox(state)
        |> drain_pending(state.pending_image_ids, state)

      :ignored ->
        {image_cache, state.pending_image_ids}
    end
  end

  def apply_cache_down(state, _ref, _reason) do
    {state.image_cache, state.pending_image_ids}
  end

  @doc """
  Drains queued attachment prefetch IDs while in-flight capacity is available.
  """
  def drain_pending(cache, [], _state), do: {cache, []}

  def drain_pending(cache, pending_ids, state) do
    if Timeline.effective_image_protocol(state) == :off do
      {cache, []}
    else
      do_drain_pending_images(cache, pending_ids, state, [])
    end
  end

  @doc """
  Retries fetching the currently viewed lightbox image if it is missing from cache.
  """
  def maybe_retry_lightbox(
        cache,
        %{popup: %{kind: :image, attachment: %{id: id}}} = state
      ) do
    proto = Timeline.effective_image_protocol(state)

    if proto != :off and ImageCache.lookup(cache, id) == :miss do
      ImageCache.request(cache, id, state.scope)
    else
      cache
    end
  end

  def maybe_retry_lightbox(cache, _state), do: cache

  @doc """
  Closes an active image lightbox popup while leaving other popups untouched.
  """
  def maybe_close_image_popup(%{kind: :image}), do: nil
  def maybe_close_image_popup(popup), do: popup

  @doc """
  Opens the image lightbox popup for `msg` if it has at least one attachment.
  """
  def open_lightbox(state, msg) do
    case message_attachments(msg) do
      [] ->
        %{state | notice: "Selected message has no image attachment."}

      [att | _] ->
        tag = MessageTags.tag_for(state.message_tags, msg.id)
        proto = Timeline.effective_image_protocol(state)
        cache = maybe_request_attachment(state.image_cache, att.id, state.scope, proto)

        %{
          state
          | image_cache: cache,
            popup: %{kind: :image, message_id: msg.id, tag: tag, attachment: att},
            notice: "Viewing #{att.filename} (Esc to close)."
        }
    end
  end

  @doc """
  Updates the session's image protocol mode, resetting or prefetching the cache.
  """
  def apply_imgproto_mode(state, mode) do
    next_state = %{state | image_protocol_mode: mode}
    new_eff = Timeline.effective_image_protocol(next_state)
    _ = state.set_image_protocol_fn.(new_eff)

    {cache, pending} =
      if new_eff == :off do
        {ImageCache.reset(state.image_cache), []}
      else
        {ImageCache.prefetch_messages(state.image_cache, state.messages, state.scope,
           protocol: new_eff
         ), state.pending_image_ids}
      end

    %{
      next_state
      | image_cache: cache,
        pending_image_ids: pending,
        notice: "Image protocol set to #{mode} (effective: #{new_eff})."
    }
  end

  @doc """
  Collects unique attachment IDs referenced by a deleted message or open lightbox.
  """
  def deleted_message_attachment_ids(messages, popup, deleted_id) do
    msg_ids =
      messages
      |> Enum.filter(&(&1.id == deleted_id))
      |> Enum.flat_map(&message_attachment_ids/1)

    popup_ids =
      case popup do
        %{kind: :image, message_id: ^deleted_id, attachment: %{id: att_id}}
        when is_binary(att_id) ->
          [att_id]

        _ ->
          []
      end

    Enum.uniq(msg_ids ++ popup_ids)
  end

  @doc """
  Finds the most recent message in `messages` containing at least one attachment.
  """
  def latest_attachment_message(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(&(message_attachments(&1) != []))
  end

  @doc """
  Returns the loaded attachment list for a message, or `[]`.
  """
  def message_attachments(%{attachments: attachments}) when is_list(attachments), do: attachments
  def message_attachments(_msg), do: []

  defp message_attachment_ids(msg) do
    for %{id: att_id} <- message_attachments(msg), is_binary(att_id), att_id != "", do: att_id
  end

  defp attachment_present_in_room?(state, attachment_id) when is_binary(attachment_id) do
    in_messages? =
      Enum.any?(state.messages, fn msg ->
        Enum.any?(message_attachments(msg), &(Map.get(&1, :id) == attachment_id))
      end)

    in_messages? or lightbox_attachment_id?(state.popup, attachment_id)
  end

  defp attachment_present_in_room?(_state, _attachment_id), do: false

  defp lightbox_attachment_id?(%{kind: :image, attachment: %{id: id}}, id), do: true
  defp lightbox_attachment_id?(_popup, _id), do: false

  defp missed_attachment_ids(cache, messages) do
    if MapSet.size(cache.in_flight) >= cache.max_entries do
      messages
      |> Enum.reverse()
      |> Enum.flat_map(&message_attachment_ids/1)
      |> Enum.uniq()
      |> Enum.filter(&(ImageCache.lookup(cache, &1) == :miss))
    else
      []
    end
  end

  defp merge_pending_image_ids([], existing, _max_entries), do: existing

  defp merge_pending_image_ids(new_ids, existing, max_entries) do
    (new_ids ++ existing)
    |> Enum.uniq()
    |> Enum.take(max_entries)
  end

  defp do_drain_pending_images(cache, [], _state, remaining_rev) do
    {cache, Enum.reverse(remaining_rev)}
  end

  defp do_drain_pending_images(cache, [att_id | rest], state, remaining_rev) do
    cond do
      not attachment_present_in_room?(state, att_id) ->
        do_drain_pending_images(cache, rest, state, remaining_rev)

      ImageCache.lookup(cache, att_id) != :miss ->
        do_drain_pending_images(cache, rest, state, remaining_rev)

      MapSet.size(cache.in_flight) < cache.max_entries ->
        next_cache = ImageCache.request(cache, att_id, state.scope)
        do_drain_pending_images(next_cache, rest, state, remaining_rev)

      true ->
        {cache, Enum.reverse(remaining_rev, [att_id | rest])}
    end
  end

  defp maybe_request_attachment(cache, _att_id, _scope, :off), do: cache

  defp maybe_request_attachment(cache, att_id, scope, _proto),
    do: ImageCache.request(cache, att_id, scope)
end
