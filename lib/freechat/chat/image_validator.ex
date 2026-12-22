defmodule Freechat.Chat.ImageValidator do
  @moduledoc """
  Validates uploaded image binaries using pure-Elixir magic-byte sniffing,
  pre-decode header dimension checks, and full decode verification via
  `ExRatatui.Image`.
  """

  import Bitwise

  alias Freechat.Chat.ImageSanitizer

  @default_max_bytes 5_000_000
  @default_max_dimension 4096
  @default_max_pixels 16_777_216
  @default_max_frames 300
  @default_max_total_pixels 67_108_864
  @max_jpeg_header_segments 512
  @max_container_blocks 4096

  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @jpeg_sof_markers [
    0xC0,
    0xC1,
    0xC2,
    0xC3,
    0xC5,
    0xC6,
    0xC7,
    0xC9,
    0xCA,
    0xCB,
    0xCD,
    0xCE,
    0xCF
  ]
  @jpeg_standalone_markers [0x01]

  @type error_reason ::
          :empty
          | :too_large
          | :unsupported_format
          | :dimensions_too_large
          | :too_many_frames
          | :invalid_image

  @type metadata :: %{
          content_type: String.t(),
          byte_size: pos_integer(),
          width: pos_integer(),
          height: pos_integer(),
          sha256: String.t()
        }

  @doc """
  Validates raw image `bytes` and returns verified metadata.

  ## Options

    * `:max_bytes` - maximum allowed byte size (defaults to
      `Application.get_env(:freechat, :max_image_upload_bytes, 5_000_000)`).
    * `:max_dimension` - maximum allowed width or height in pixels (defaults to `4096`).
    * `:max_pixels` - maximum allowed `width * height` pixel count (defaults to `16_777_216`).
    * `:max_frames` - maximum allowed animation frame count (defaults to `300`).
    * `:max_total_pixels` - maximum allowed cumulative pixel count across animation
      frames (defaults to `max(67_108_864, max_pixels)`).
  """
  @spec validate(binary(), keyword()) :: {:ok, metadata()} | {:error, error_reason()}
  def validate(bytes, opts \\ [])
  def validate(<<>>, _opts), do: {:error, :empty}

  def validate(bytes, opts) when is_binary(bytes) and is_list(opts) do
    if Keyword.keyword?(opts) do
      do_validate(bytes, opts)
    else
      {:error, :invalid_image}
    end
  end

  def validate(_bytes, _opts), do: {:error, :invalid_image}

  @doc """
  Validates raw image `bytes`, strips metadata via `ImageSanitizer`, verifies the
  sanitized output decodes cleanly, and returns `{:ok, sanitized_bytes, metadata}`.

  Accepts all options of `validate/2` plus `:preserve_orientation` (default `true`).
  """
  @spec validate_and_sanitize(binary(), keyword()) ::
          {:ok, binary(), metadata()} | {:error, error_reason()}
  def validate_and_sanitize(bytes, opts \\ [])
  def validate_and_sanitize(<<>>, _opts), do: {:error, :empty}

  def validate_and_sanitize(bytes, opts) when is_binary(bytes) and is_list(opts) do
    if Keyword.keyword?(opts) do
      do_validate_and_sanitize(bytes, opts)
    else
      {:error, :invalid_image}
    end
  end

  def validate_and_sanitize(_bytes, _opts), do: {:error, :invalid_image}

  defp do_validate(bytes, opts) do
    with {:ok, limits} <- resolve_limits(opts),
         {:ok, content_type} <- run_predecode_checks(bytes, limits),
         {:ok, decoded_dims} <- decode_dimensions(bytes),
         :ok <- check_dimensions(decoded_dims, limits.max_dimension, limits.max_pixels) do
      {width, height} = decoded_dims

      {:ok,
       %{
         content_type: content_type,
         byte_size: byte_size(bytes),
         width: width,
         height: height,
         sha256: sha256_hex(bytes)
       }}
    end
  end

  defp do_validate_and_sanitize(bytes, opts) do
    preserve_orientation = Keyword.get(opts, :preserve_orientation, true)

    with {:ok, limits} <- resolve_limits(opts),
         {:ok, content_type} <- run_predecode_checks(bytes, limits),
         {:ok, sanitized} <-
           ImageSanitizer.strip_metadata(content_type, bytes,
             preserve_orientation: preserve_orientation
           ),
         :ok <- check_byte_size(sanitized, limits.max_bytes),
         {:ok, decoded_dims} <- decode_dimensions(sanitized),
         :ok <- check_dimensions(decoded_dims, limits.max_dimension, limits.max_pixels) do
      {width, height} = decoded_dims

      {:ok, sanitized,
       %{
         content_type: content_type,
         byte_size: byte_size(sanitized),
         width: width,
         height: height,
         sha256: sha256_hex(sanitized)
       }}
    end
  end

  defp run_predecode_checks(bytes, limits) do
    with :ok <- check_byte_size(bytes, limits.max_bytes),
         {:ok, content_type} <- detect_format(bytes),
         {:ok, header_dims} <- parse_header_dimensions(content_type, bytes, limits),
         :ok <- check_dimensions(header_dims, limits.max_dimension, limits.max_pixels),
         :ok <- check_container_frames(content_type, bytes, limits) do
      {:ok, content_type}
    end
  end

  defp resolve_limits(opts) do
    with {:ok, max_bytes} <- resolve_max_bytes(opts),
         {:ok, max_dimension} <- resolve_pos_int_opt(opts, :max_dimension, @default_max_dimension),
         {:ok, max_pixels} <- resolve_pos_int_opt(opts, :max_pixels, @default_max_pixels),
         {:ok, max_frames} <- resolve_pos_int_opt(opts, :max_frames, @default_max_frames),
         {:ok, max_total_pixels} <-
           resolve_pos_int_opt(
             opts,
             :max_total_pixels,
             max(@default_max_total_pixels, max_pixels)
           ) do
      {:ok,
       %{
         max_bytes: max_bytes,
         max_dimension: max_dimension,
         max_pixels: max_pixels,
         max_frames: max_frames,
         max_total_pixels: max_total_pixels
       }}
    end
  end

  defp resolve_max_bytes(opts) do
    case Keyword.fetch(opts, :max_bytes) do
      :error ->
        {:ok, default_max_bytes()}

      {:ok, value} when is_integer(value) and value >= 0 ->
        {:ok, value}

      {:ok, _invalid} ->
        {:error, :invalid_image}
    end
  end

  defp default_max_bytes do
    case Application.get_env(:freechat, :max_image_upload_bytes) do
      value when is_integer(value) and value >= 0 -> value
      _ -> @default_max_bytes
    end
  end

  defp resolve_pos_int_opt(opts, key, default) do
    case Keyword.fetch(opts, key) do
      :error ->
        {:ok, default}

      {:ok, value} when is_integer(value) and value > 0 ->
        {:ok, value}

      {:ok, _invalid} ->
        {:error, :invalid_image}
    end
  end

  defp check_byte_size(bytes, max_bytes) when is_integer(max_bytes) and max_bytes >= 0 do
    if byte_size(bytes) <= max_bytes, do: :ok, else: {:error, :too_large}
  end

  defp check_byte_size(_bytes, _max_bytes), do: {:error, :invalid_image}

  defp detect_format(<<@png_signature, _rest::binary>>), do: {:ok, "image/png"}
  defp detect_format(<<0xFF, 0xD8, 0xFF, _rest::binary>>), do: {:ok, "image/jpeg"}
  defp detect_format(<<"GIF87a", _rest::binary>>), do: {:ok, "image/gif"}
  defp detect_format(<<"GIF89a", _rest::binary>>), do: {:ok, "image/gif"}
  defp detect_format(<<"RIFF", _size::32-little, "WEBP", _rest::binary>>), do: {:ok, "image/webp"}
  defp detect_format(_bytes), do: {:error, :unsupported_format}

  defp parse_header_dimensions("image/png", bytes, _limits), do: parse_png_dimensions(bytes)
  defp parse_header_dimensions("image/gif", bytes, _limits), do: parse_gif_dimensions(bytes)
  defp parse_header_dimensions("image/webp", bytes, _limits), do: parse_webp_dimensions(bytes)

  defp parse_header_dimensions("image/jpeg", bytes, limits),
    do: parse_and_check_jpeg(bytes, limits.max_dimension, limits.max_pixels)

  defp check_container_frames("image/png", bytes, limits), do: check_png_chunks(bytes, limits)
  defp check_container_frames("image/gif", bytes, limits), do: check_gif_frames(bytes, limits)
  defp check_container_frames("image/webp", bytes, limits), do: check_webp_chunks(bytes, limits)
  defp check_container_frames(_content_type, _bytes, _limits), do: :ok

  defp parse_png_dimensions(
         <<@png_signature, 13::32-big, "IHDR", width::32-big, height::32-big, _rest::binary>>
       )
       when width > 0 and height > 0 do
    {:ok, {width, height}}
  end

  defp parse_png_dimensions(_bytes), do: {:error, :invalid_image}

  defp check_png_chunks(<<@png_signature, rest::binary>>, limits) do
    scan_png_chunks(rest, limits, {0, 0, 0})
  end

  defp check_png_chunks(_bytes, _limits), do: {:error, :invalid_image}

  defp scan_png_chunks(_rest, _limits, {_frames, _total_px, count})
       when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp scan_png_chunks(<<length::32-big, type::4-binary, rest::binary>>, limits, state)
       when byte_size(rest) >= length + 4 do
    data = binary_part(rest, 0, length)
    next_offset = length + 4
    tail = binary_part(rest, next_offset, byte_size(rest) - next_offset)

    if type == "IEND" do
      if length == 0, do: :ok, else: {:error, :invalid_image}
    else
      with {:ok, next_state} <- validate_png_chunk(type, length, data, limits, state) do
        scan_png_chunks(tail, limits, next_state)
      end
    end
  end

  defp scan_png_chunks(_rest, _limits, _state), do: {:error, :invalid_image}

  defp validate_png_chunk("acTL", 8, <<num_frames::32-big, _plays::32-big>>, limits, state) do
    {frames, total_px, count} = state

    cond do
      num_frames == 0 -> {:error, :invalid_image}
      num_frames > limits.max_frames -> {:error, :too_many_frames}
      true -> {:ok, {frames, total_px, count + 1}}
    end
  end

  defp validate_png_chunk("acTL", _length, _data, _limits, _state), do: {:error, :invalid_image}

  defp validate_png_chunk(
         "fcTL",
         26,
         <<_seq::32-big, fw::32-big, fh::32-big, _rest::binary>>,
         limits,
         {frames, total_px, count}
       ) do
    with :ok <- check_frame_budget({fw, fh}, frames + 1, total_px, limits) do
      {:ok, {frames + 1, total_px + fw * fh, count + 1}}
    end
  end

  defp validate_png_chunk("fcTL", _length, _data, _limits, _state), do: {:error, :invalid_image}

  defp validate_png_chunk(_type, _length, _data, _limits, {frames, total_px, count}) do
    {:ok, {frames, total_px, count + 1}}
  end

  defp parse_gif_dimensions(
         <<"GIF", version::2-binary, "a", width::16-little, height::16-little, _rest::binary>>
       )
       when version in ["87", "89"] and width > 0 and height > 0 do
    {:ok, {width, height}}
  end

  defp parse_gif_dimensions(_bytes), do: {:error, :invalid_image}

  defp check_gif_frames(
         <<"GIF", _ver::2-binary, "a", _w::16-little, _h::16-little, packed::8, _bg::8,
           _aspect::8, rest::binary>>,
         limits
       ) do
    gct_bytes = if band(packed, 0x80) != 0, do: 3 * bsl(1, band(packed, 0x07) + 1), else: 0

    case rest do
      <<_gct::binary-size(^gct_bytes), blocks::binary>> ->
        scan_gif_blocks(blocks, limits, {0, 0, 0})

      _ ->
        {:error, :invalid_image}
    end
  end

  defp check_gif_frames(_bytes, _limits), do: {:error, :invalid_image}

  defp scan_gif_blocks(<<0x3B, _rest::binary>>, _limits, {frames, _total_px, _count}) do
    if frames >= 1, do: :ok, else: {:error, :invalid_image}
  end

  defp scan_gif_blocks(<<>>, _limits, {frames, _total_px, _count}) do
    if frames >= 1, do: :ok, else: {:error, :invalid_image}
  end

  defp scan_gif_blocks(_rest, _limits, {_frames, _total_px, count})
       when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp scan_gif_blocks(<<0x21, _label::8, rest::binary>>, limits, {frames, total_px, count}) do
    case skip_gif_subblocks(rest) do
      {:ok, tail} -> scan_gif_blocks(tail, limits, {frames, total_px, count + 1})
      :error -> {:error, :invalid_image}
    end
  end

  defp scan_gif_blocks(
         <<0x2C, _left::16-little, _top::16-little, fw::16-little, fh::16-little, packed::8,
           rest::binary>>,
         limits,
         {frames, total_px, count}
       ) do
    lct_bytes = if band(packed, 0x80) != 0, do: 3 * bsl(1, band(packed, 0x07) + 1), else: 0

    with :ok <- check_frame_budget({fw, fh}, frames + 1, total_px, limits),
         <<_lct::binary-size(^lct_bytes), _lzw_min::8, subblocks::binary>> <- rest,
         {:ok, tail} <- skip_gif_subblocks(subblocks) do
      scan_gif_blocks(tail, limits, {frames + 1, total_px + fw * fh, count + 1})
    else
      {:error, _reason} = err -> err
      _ -> {:error, :invalid_image}
    end
  end

  defp scan_gif_blocks(_rest, _limits, _state), do: {:error, :invalid_image}

  defp skip_gif_subblocks(<<0, tail::binary>>), do: {:ok, tail}

  defp skip_gif_subblocks(<<size::8, rest::binary>>) when size > 0 do
    case rest do
      <<_data::binary-size(^size), tail::binary>> -> skip_gif_subblocks(tail)
      _ -> :error
    end
  end

  defp skip_gif_subblocks(_rest), do: :error

  defp parse_webp_dimensions(<<"RIFF", _size::32-little, "WEBP", chunks::binary>>) do
    parse_webp_chunks(chunks)
  end

  defp parse_webp_dimensions(_bytes), do: {:error, :invalid_image}

  defp parse_webp_chunks(<<"VP8 ", chunk_size::32-little, rest::binary>>)
       when chunk_size >= 10 and byte_size(rest) >= chunk_size do
    parse_vp8_payload(binary_part(rest, 0, chunk_size))
  end

  defp parse_webp_chunks(<<"VP8L", chunk_size::32-little, rest::binary>>)
       when chunk_size >= 5 and byte_size(rest) >= chunk_size do
    parse_vp8l_payload(binary_part(rest, 0, chunk_size))
  end

  defp parse_webp_chunks(
         <<"VP8X", 10::32-little, _flags::32-little, width_m1::24-little, height_m1::24-little,
           _rest::binary>>
       ) do
    {:ok, {width_m1 + 1, height_m1 + 1}}
  end

  defp parse_webp_chunks(<<fourcc::4-binary, chunk_size::32-little, rest::binary>>)
       when fourcc not in ["VP8 ", "VP8L", "VP8X"] do
    case extract_riff_chunk(rest, chunk_size) do
      {:ok, _payload, tail} -> parse_webp_chunks(tail)
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_webp_chunks(_chunks), do: {:error, :invalid_image}

  defp check_webp_chunks(<<"RIFF", _size::32-little, "WEBP", chunks::binary>>, limits) do
    case scan_webp_chunks(chunks, limits, 0, {0, 0, 0}) do
      {:ok, _state} -> :ok
      {:error, _reason} = err -> err
    end
  end

  defp check_webp_chunks(_bytes, _limits), do: {:error, :invalid_image}

  defp scan_webp_chunks(<<>>, _limits, _depth, state), do: {:ok, state}

  defp scan_webp_chunks(_rest, _limits, _depth, {_frames, _total_px, count})
       when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp scan_webp_chunks(
         <<fourcc::4-binary, chunk_size::32-little, rest::binary>>,
         limits,
         depth,
         state
       ) do
    with {:ok, payload, tail} <- extract_riff_chunk(rest, chunk_size),
         {:ok, next_state} <-
           validate_webp_chunk(fourcc, chunk_size, payload, limits, depth, state) do
      scan_webp_chunks(tail, limits, depth, next_state)
    end
  end

  defp scan_webp_chunks(_trailing_garbage, _limits, _depth, _state),
    do: {:error, :invalid_image}

  defp extract_riff_chunk(rest, chunk_size) when byte_size(rest) < chunk_size do
    {:error, :invalid_image}
  end

  defp extract_riff_chunk(rest, chunk_size) do
    payload = binary_part(rest, 0, chunk_size)
    remaining = byte_size(rest) - chunk_size

    cond do
      rem(chunk_size, 2) == 0 ->
        {:ok, payload, binary_part(rest, chunk_size, remaining)}

      remaining == 0 ->
        {:ok, payload, <<>>}

      true ->
        {:ok, payload, binary_part(rest, chunk_size + 1, remaining - 1)}
    end
  end

  defp validate_webp_chunk("VP8 ", chunk_size, payload, limits, _depth, {frames, total_px, count})
       when chunk_size >= 10 do
    with {:ok, dims} <- parse_vp8_payload(payload),
         :ok <- check_dimensions(dims, limits.max_dimension, limits.max_pixels) do
      {:ok, {frames, total_px, count + 1}}
    end
  end

  defp validate_webp_chunk("VP8 ", _chunk_size, _payload, _limits, _depth, _state),
    do: {:error, :invalid_image}

  defp validate_webp_chunk("VP8L", chunk_size, payload, limits, _depth, {frames, total_px, count})
       when chunk_size >= 5 do
    with {:ok, dims} <- parse_vp8l_payload(payload),
         :ok <- check_dimensions(dims, limits.max_dimension, limits.max_pixels) do
      {:ok, {frames, total_px, count + 1}}
    end
  end

  defp validate_webp_chunk("VP8L", _chunk_size, _payload, _limits, _depth, _state),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(
         "VP8X",
         10,
         <<_flags::32-little, width_m1::24-little, height_m1::24-little>>,
         limits,
         0,
         {frames, total_px, count}
       ) do
    with :ok <-
           check_dimensions(
             {width_m1 + 1, height_m1 + 1},
             limits.max_dimension,
             limits.max_pixels
           ) do
      {:ok, {frames, total_px, count + 1}}
    end
  end

  defp validate_webp_chunk("VP8X", _chunk_size, _payload, _limits, _depth, _state),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(
         "ANMF",
         chunk_size,
         <<_x::24-little, _y::24-little, w_m1::24-little, h_m1::24-little, _dur::24-little,
           _flags::8, subchunks::binary>>,
         limits,
         0,
         {frames, total_px, count}
       )
       when chunk_size >= 16 do
    fw = w_m1 + 1
    fh = h_m1 + 1

    with :ok <- check_frame_budget({fw, fh}, frames + 1, total_px, limits) do
      scan_webp_chunks(subchunks, limits, 1, {frames + 1, total_px + fw * fh, count + 1})
    end
  end

  defp validate_webp_chunk("ANMF", _chunk_size, _payload, _limits, _depth, _state),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(
         "ALPH",
         _chunk_size,
         _payload,
         _limits,
         1,
         {frames, total_px, count}
       ),
       do: {:ok, {frames, total_px, count + 1}}

  defp validate_webp_chunk(_fourcc, _chunk_size, _payload, _limits, 1, _state),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(
         _fourcc,
         _chunk_size,
         _payload,
         _limits,
         _depth,
         {frames, total_px, count}
       ),
       do: {:ok, {frames, total_px, count + 1}}

  defp parse_vp8l_payload(<<0x2F, bits::32-little, _rest::binary>>)
       when bsr(bits, 29) == 0 do
    width = band(bits, 0x3FFF) + 1
    height = band(bsr(bits, 14), 0x3FFF) + 1
    {:ok, {width, height}}
  end

  defp parse_vp8l_payload(_payload), do: {:error, :invalid_image}

  defp parse_vp8_payload(
         <<frame_tag::8, _b1::8, _b2::8, 0x9D, 0x01, 0x2A, raw_w::16-little, raw_h::16-little,
           _rest::binary>>
       )
       when band(frame_tag, 1) == 0 do
    width = band(raw_w, 0x3FFF)
    height = band(raw_h, 0x3FFF)
    if width > 0 and height > 0, do: {:ok, {width, height}}, else: {:error, :invalid_image}
  end

  defp parse_vp8_payload(_payload), do: {:error, :invalid_image}

  defp parse_and_check_jpeg(<<0xFF, 0xD8, rest::binary>>, max_dim, max_px) do
    scan_jpeg_markers(rest, max_dim, max_px, nil, 0)
  end

  defp parse_and_check_jpeg(_bytes, _max_dim, _max_px), do: {:error, :invalid_image}

  defp scan_jpeg_markers(_rest, _max_dim, _max_px, _sof_dims, segments)
       when segments >= @max_jpeg_header_segments do
    {:error, :invalid_image}
  end

  defp scan_jpeg_markers(<<0xFF, rest::binary>>, max_dim, max_px, sof_dims, segments) do
    scan_jpeg_after_ff(rest, max_dim, max_px, sof_dims, segments)
  end

  defp scan_jpeg_markers(_rest, _max_dim, _max_px, _sof_dims, _segments),
    do: {:error, :invalid_image}

  defp scan_jpeg_after_ff(<<0xFF, rest::binary>>, max_dim, max_px, sof_dims, segments) do
    scan_jpeg_after_ff(rest, max_dim, max_px, sof_dims, segments)
  end

  defp scan_jpeg_after_ff(<<0xDA, length::16-big, rest::binary>>, _max_dim, _max_px, sof_dims, _)
       when not is_nil(sof_dims) and length >= 6 and byte_size(rest) > length - 2 do
    {:ok, sof_dims}
  end

  defp scan_jpeg_after_ff(<<marker, _rest::binary>>, _max_dim, _max_px, _sof_dims, _segments)
       when marker in [0x00, 0xD9, 0xDA] do
    {:error, :invalid_image}
  end

  defp scan_jpeg_after_ff(<<marker, rest::binary>>, max_dim, max_px, sof_dims, segments)
       when marker in @jpeg_standalone_markers do
    scan_jpeg_markers(rest, max_dim, max_px, sof_dims, segments + 1)
  end

  defp scan_jpeg_after_ff(
         <<marker, length::16-big, _precision::8, height::16-big, width::16-big,
           num_components::8, _rest::binary>> = all,
         max_dim,
         max_px,
         sof_dims,
         segments
       )
       when marker in @jpeg_sof_markers and length >= 11 and num_components >= 1 and
              length == 8 + 3 * num_components and width > 0 and height > 0 do
    skip = length - 2

    with :ok <- check_dimensions({width, height}, max_dim, max_px),
         true <- is_nil(sof_dims),
         <<_m::8, _l::16-big, _segment::binary-size(^skip), tail::binary>> <- all do
      scan_jpeg_markers(tail, max_dim, max_px, {width, height}, segments + 1)
    else
      {:error, _reason} = err -> err
      _ -> {:error, :invalid_image}
    end
  end

  defp scan_jpeg_after_ff(<<marker, _rest::binary>>, _max_dim, _max_px, _sof_dims, _segments)
       when marker in @jpeg_sof_markers do
    {:error, :invalid_image}
  end

  defp scan_jpeg_after_ff(
         <<_marker, length::16-big, rest::binary>>,
         max_dim,
         max_px,
         sof_dims,
         segs
       )
       when length >= 2 do
    skip = length - 2

    case rest do
      <<_segment::binary-size(^skip), tail::binary>> ->
        scan_jpeg_markers(tail, max_dim, max_px, sof_dims, segs + 1)

      _ ->
        {:error, :invalid_image}
    end
  end

  defp scan_jpeg_after_ff(_rest, _max_dim, _max_px, _sof_dims, _segments),
    do: {:error, :invalid_image}

  defp check_frame_budget({width, height}, frame_count, prev_total_pixels, limits) do
    if frame_count > limits.max_frames do
      {:error, :too_many_frames}
    else
      check_frame_dimensions_and_budget({width, height}, prev_total_pixels, limits)
    end
  end

  defp check_frame_dimensions_and_budget({width, height}, prev_total_pixels, limits) do
    with :ok <- check_dimensions({width, height}, limits.max_dimension, limits.max_pixels) do
      if prev_total_pixels + width * height <= limits.max_total_pixels do
        :ok
      else
        {:error, :dimensions_too_large}
      end
    end
  end

  defp check_dimensions({width, height}, max_dimension, max_pixels)
       when is_integer(width) and width > 0 and is_integer(height) and height > 0 and
              is_integer(max_dimension) and max_dimension > 0 and is_integer(max_pixels) and
              max_pixels > 0 do
    if within_bounds?(width, height, max_dimension, max_pixels) do
      :ok
    else
      {:error, :dimensions_too_large}
    end
  end

  defp check_dimensions(_dims, _max_dimension, _max_pixels), do: {:error, :invalid_image}

  defp within_bounds?(width, height, max_dimension, max_pixels) do
    width <= max_dimension and height <= max_dimension and width * height <= max_pixels
  end

  defp decode_dimensions(bytes) do
    case ExRatatui.Image.new(bytes) do
      {:ok, image} ->
        case ExRatatui.Image.dimensions(image) do
          {width, height}
          when is_integer(width) and width > 0 and is_integer(height) and height > 0 ->
            {:ok, {width, height}}

          _ ->
            {:error, :invalid_image}
        end

      {:error, _reason} ->
        {:error, :invalid_image}
    end
  end

  defp sha256_hex(bytes) do
    :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  end
end
