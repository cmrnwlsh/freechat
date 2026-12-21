defmodule Freechat.Chat.ImageValidator do
  @moduledoc """
  Validates uploaded image binaries using pure-Elixir magic-byte sniffing,
  pre-decode header dimension checks, and full decode verification via
  `ExRatatui.Image`.
  """

  import Bitwise

  @default_max_bytes 5_000_000
  @default_max_dimension 4096
  @default_max_pixels 16_777_216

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
  @jpeg_standalone_markers [0x01, 0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8]

  @type error_reason ::
          :empty
          | :too_large
          | :unsupported_format
          | :dimensions_too_large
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

  defp do_validate(bytes, opts) do
    with {:ok, {max_bytes, max_dimension, max_pixels}} <- resolve_limits(opts),
         :ok <- check_byte_size(bytes, max_bytes),
         {:ok, content_type} <- detect_format(bytes),
         {:ok, header_dims} <- parse_header_dimensions(content_type, bytes),
         :ok <- check_dimensions(header_dims, max_dimension, max_pixels),
         :ok <- check_gif_frames(content_type, bytes, max_dimension, max_pixels),
         :ok <- check_webp_chunks(content_type, bytes, max_dimension, max_pixels),
         {:ok, decoded_dims} <- decode_dimensions(bytes),
         :ok <- check_dimensions(decoded_dims, max_dimension, max_pixels) do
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

  defp resolve_limits(opts) do
    with {:ok, max_bytes} <- resolve_max_bytes(opts),
         {:ok, max_dimension} <- resolve_pos_int_opt(opts, :max_dimension, @default_max_dimension),
         {:ok, max_pixels} <- resolve_pos_int_opt(opts, :max_pixels, @default_max_pixels) do
      {:ok, {max_bytes, max_dimension, max_pixels}}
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

  defp parse_header_dimensions("image/png", bytes), do: parse_png_dimensions(bytes)
  defp parse_header_dimensions("image/gif", bytes), do: parse_gif_dimensions(bytes)
  defp parse_header_dimensions("image/webp", bytes), do: parse_webp_dimensions(bytes)
  defp parse_header_dimensions("image/jpeg", bytes), do: parse_jpeg_dimensions(bytes)

  defp parse_png_dimensions(
         <<@png_signature, 13::32-big, "IHDR", width::32-big, height::32-big, _rest::binary>>
       )
       when width > 0 and height > 0 do
    {:ok, {width, height}}
  end

  defp parse_png_dimensions(_bytes), do: {:error, :invalid_image}

  defp parse_gif_dimensions(
         <<"GIF", version::2-binary, "a", width::16-little, height::16-little, _rest::binary>>
       )
       when version in ["87", "89"] and width > 0 and height > 0 do
    {:ok, {width, height}}
  end

  defp parse_gif_dimensions(_bytes), do: {:error, :invalid_image}

  defp check_gif_frames(
         "image/gif",
         <<"GIF", _ver::2-binary, "a", _w::16-little, _h::16-little, packed::8, _bg::8,
           _aspect::8, rest::binary>>,
         max_dimension,
         max_pixels
       ) do
    gct_bytes = if band(packed, 0x80) != 0, do: 3 * bsl(1, band(packed, 0x07) + 1), else: 0

    case rest do
      <<_gct::binary-size(^gct_bytes), blocks::binary>> ->
        scan_gif_blocks(blocks, max_dimension, max_pixels)

      _ ->
        {:error, :invalid_image}
    end
  end

  defp check_gif_frames("image/gif", _bytes, _max_dimension, _max_pixels),
    do: {:error, :invalid_image}

  defp check_gif_frames(_content_type, _bytes, _max_dimension, _max_pixels), do: :ok

  defp scan_gif_blocks(<<0x3B, _rest::binary>>, _max_dim, _max_px), do: :ok
  defp scan_gif_blocks(<<>>, _max_dim, _max_px), do: :ok

  defp scan_gif_blocks(<<0x21, _label::8, rest::binary>>, max_dim, max_px) do
    case skip_gif_subblocks(rest) do
      {:ok, tail} -> scan_gif_blocks(tail, max_dim, max_px)
      :error -> {:error, :invalid_image}
    end
  end

  defp scan_gif_blocks(
         <<0x2C, _left::16-little, _top::16-little, fw::16-little, fh::16-little, packed::8,
           rest::binary>>,
         max_dim,
         max_px
       ) do
    lct_bytes = if band(packed, 0x80) != 0, do: 3 * bsl(1, band(packed, 0x07) + 1), else: 0

    with :ok <- check_dimensions({fw, fh}, max_dim, max_px),
         <<_lct::binary-size(^lct_bytes), _lzw_min::8, subblocks::binary>> <- rest,
         {:ok, tail} <- skip_gif_subblocks(subblocks) do
      scan_gif_blocks(tail, max_dim, max_px)
    else
      {:error, _reason} = err -> err
      _ -> {:error, :invalid_image}
    end
  end

  defp scan_gif_blocks(_rest, _max_dim, _max_px), do: {:error, :invalid_image}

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

  defp check_webp_chunks(
         "image/webp",
         <<"RIFF", _size::32-little, "WEBP", chunks::binary>>,
         max_dimension,
         max_pixels
       ) do
    scan_webp_chunks(chunks, max_dimension, max_pixels, 0)
  end

  defp check_webp_chunks("image/webp", _bytes, _max_dimension, _max_pixels),
    do: {:error, :invalid_image}

  defp check_webp_chunks(_content_type, _bytes, _max_dimension, _max_pixels), do: :ok

  defp scan_webp_chunks(<<>>, _max_dim, _max_px, _depth), do: :ok

  defp scan_webp_chunks(
         <<fourcc::4-binary, chunk_size::32-little, rest::binary>>,
         max_dim,
         max_px,
         depth
       ) do
    with {:ok, payload, tail} <- extract_riff_chunk(rest, chunk_size),
         :ok <- validate_webp_chunk(fourcc, chunk_size, payload, max_dim, max_px, depth) do
      scan_webp_chunks(tail, max_dim, max_px, depth)
    end
  end

  defp scan_webp_chunks(_trailing_garbage, _max_dim, _max_px, _depth),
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

  defp validate_webp_chunk("VP8 ", chunk_size, payload, max_dim, max_px, _depth)
       when chunk_size >= 10 do
    case parse_vp8_payload(payload) do
      {:ok, dims} -> check_dimensions(dims, max_dim, max_px)
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_webp_chunk("VP8 ", _chunk_size, _payload, _max_dim, _max_px, _depth),
    do: {:error, :invalid_image}

  defp validate_webp_chunk("VP8L", chunk_size, payload, max_dim, max_px, _depth)
       when chunk_size >= 5 do
    case parse_vp8l_payload(payload) do
      {:ok, dims} -> check_dimensions(dims, max_dim, max_px)
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_webp_chunk("VP8L", _chunk_size, _payload, _max_dim, _max_px, _depth),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(
         "VP8X",
         10,
         <<_flags::32-little, width_m1::24-little, height_m1::24-little>>,
         max_dim,
         max_px,
         0
       ) do
    check_dimensions({width_m1 + 1, height_m1 + 1}, max_dim, max_px)
  end

  defp validate_webp_chunk("VP8X", _chunk_size, _payload, _max_dim, _max_px, _depth),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(
         "ANMF",
         chunk_size,
         <<_x::24-little, _y::24-little, w_m1::24-little, h_m1::24-little, _dur::24-little,
           _flags::8, subchunks::binary>>,
         max_dim,
         max_px,
         0
       )
       when chunk_size >= 16 do
    case check_dimensions({w_m1 + 1, h_m1 + 1}, max_dim, max_px) do
      :ok -> scan_webp_chunks(subchunks, max_dim, max_px, 1)
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_webp_chunk("ANMF", _chunk_size, _payload, _max_dim, _max_px, _depth),
    do: {:error, :invalid_image}

  defp validate_webp_chunk(_fourcc, _chunk_size, _payload, _max_dim, _max_px, _depth), do: :ok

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

  defp parse_jpeg_dimensions(<<0xFF, 0xD8, rest::binary>>), do: scan_jpeg_markers(rest)
  defp parse_jpeg_dimensions(_bytes), do: {:error, :invalid_image}

  defp scan_jpeg_markers(<<0xFF, rest::binary>>), do: scan_jpeg_after_ff(rest)
  defp scan_jpeg_markers(_rest), do: {:error, :invalid_image}

  defp scan_jpeg_after_ff(<<0xFF, rest::binary>>), do: scan_jpeg_after_ff(rest)

  defp scan_jpeg_after_ff(<<marker, _rest::binary>>) when marker in [0x00, 0xD9, 0xDA] do
    {:error, :invalid_image}
  end

  defp scan_jpeg_after_ff(<<marker, rest::binary>>) when marker in @jpeg_standalone_markers do
    scan_jpeg_markers(rest)
  end

  defp scan_jpeg_after_ff(
         <<marker, length::16-big, _precision::8, height::16-big, width::16-big, _rest::binary>>
       )
       when marker in @jpeg_sof_markers and length >= 7 and width > 0 and height > 0 do
    {:ok, {width, height}}
  end

  defp scan_jpeg_after_ff(<<marker, _rest::binary>>) when marker in @jpeg_sof_markers do
    {:error, :invalid_image}
  end

  defp scan_jpeg_after_ff(<<_marker, length::16-big, rest::binary>>) when length >= 2 do
    skip = length - 2

    case rest do
      <<_segment::binary-size(^skip), tail::binary>> -> scan_jpeg_markers(tail)
      _ -> {:error, :invalid_image}
    end
  end

  defp scan_jpeg_after_ff(_rest), do: {:error, :invalid_image}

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
