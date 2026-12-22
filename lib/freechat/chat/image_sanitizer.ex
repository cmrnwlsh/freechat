defmodule Freechat.Chat.ImageSanitizer do
  @moduledoc """
  Pure-Elixir lossless image metadata stripper for PNG, JPEG, GIF, and WebP.

  Removes EXIF/GPS/camera metadata, XMP, IPTC, text/comment chunks, embedded
  thumbnails, unknown ancillary chunks, and trailing bytes after the container
  end marker. Optionally synthesizes a minimal 26-byte TIFF block containing
  only the `Orientation` tag (`0x0112`) when the value is in `2..8`.
  """

  import Bitwise

  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @png_allowed_chunks ~w(IHDR PLTE IDAT IEND tRNS gAMA cHRM sRGB iCCP cICP bKGD pHYs acTL fcTL fdAT)

  @jpeg_kept_markers [
    0xC0,
    0xC1,
    0xC2,
    0xC3,
    0xC4,
    0xC5,
    0xC6,
    0xC7,
    0xC9,
    0xCA,
    0xCB,
    0xCC,
    0xCD,
    0xCE,
    0xCF,
    0xDB,
    0xDC,
    0xDD
  ]
  @jpeg_standalone_markers [0x01, 0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7]

  @webp_kept_chunks ["VP8 ", "VP8L", "ALPH", "ANIM", "ICCP"]
  @webp_anmf_allowed_subchunks ["ALPH", "VP8 ", "VP8L"]
  @webp_xmp_flag 0x04
  @webp_exif_flag 0x08

  @max_container_blocks 4096
  @max_ifd_entries 256

  @doc """
  Strips metadata and trailing bytes from a validated image binary.

  ## Options

    * `:preserve_orientation` - when `true` (default), replaces any EXIF block
      carrying a valid TIFF IFD0 `Orientation` tag in `2..8` with a freshly
      synthesized 26-byte big-endian TIFF payload containing only tag `0x0112`.
      Values of `1`, missing tags, malformed TIFF data, or `false` emit no
      EXIF metadata at all.
  """
  @spec strip_metadata(String.t(), binary(), keyword()) ::
          {:ok, binary()} | {:error, :invalid_image}
  def strip_metadata(content_type, bytes, opts \\ [])

  def strip_metadata(content_type, bytes, opts)
      when is_binary(content_type) and is_binary(bytes) and is_list(opts) do
    preserve_orientation = Keyword.get(opts, :preserve_orientation, true)

    case content_type do
      "image/png" -> strip_png(bytes, preserve_orientation)
      "image/jpeg" -> strip_jpeg(bytes, preserve_orientation)
      "image/gif" -> strip_gif(bytes)
      "image/webp" -> strip_webp(bytes, preserve_orientation)
      _ -> {:error, :invalid_image}
    end
  end

  def strip_metadata(_content_type, _bytes, _opts), do: {:error, :invalid_image}

  @doc false
  @spec extract_exif_orientation(binary()) :: 2..8 | nil
  def extract_exif_orientation(<<"Exif", 0, 0, tiff::binary>>) do
    parse_tiff_orientation(tiff)
  end

  def extract_exif_orientation(tiff) when is_binary(tiff) do
    parse_tiff_orientation(tiff)
  end

  defp parse_tiff_orientation(<<"II", 42::16-little, ifd0_offset::32-little, _::binary>> = tiff) do
    read_ifd0_orientation(tiff, ifd0_offset, :little)
  end

  defp parse_tiff_orientation(<<"MM", 42::16-big, ifd0_offset::32-big, _::binary>> = tiff) do
    read_ifd0_orientation(tiff, ifd0_offset, :big)
  end

  defp parse_tiff_orientation(_tiff), do: nil

  defp read_ifd0_orientation(tiff, ifd0_offset, endian)
       when ifd0_offset >= 8 and byte_size(tiff) >= ifd0_offset + 2 do
    count = read_u16(tiff, ifd0_offset, endian)
    entries_offset = ifd0_offset + 2
    available = div(byte_size(tiff) - entries_offset, 12)
    scan_count = Enum.min([count, available, @max_ifd_entries])

    scan_ifd_entries(tiff, entries_offset, scan_count, endian)
  end

  defp read_ifd0_orientation(_tiff, _ifd0_offset, _endian), do: nil

  defp scan_ifd_entries(_tiff, _offset, 0, _endian), do: nil

  defp scan_ifd_entries(tiff, offset, remaining, endian) do
    entry = binary_part(tiff, offset, 12)

    case decode_ifd_orientation(entry, endian) do
      nil -> scan_ifd_entries(tiff, offset + 12, remaining - 1, endian)
      orientation -> orientation
    end
  end

  defp decode_ifd_orientation(
         <<0x0112::16-little, 3::16-little, 1::32-little, value::16-little, _pad::16>>,
         :little
       )
       when value in 2..8,
       do: value

  defp decode_ifd_orientation(
         <<0x0112::16-big, 3::16-big, 1::32-big, value::16-big, _pad::16>>,
         :big
       )
       when value in 2..8,
       do: value

  defp decode_ifd_orientation(_entry, _endian), do: nil

  defp read_u16(bin, offset, :little) do
    <<value::16-little>> = binary_part(bin, offset, 2)
    value
  end

  defp read_u16(bin, offset, :big) do
    <<value::16-big>> = binary_part(bin, offset, 2)
    value
  end

  defp minimal_orientation_tiff(orientation) when orientation in 2..8 do
    <<"MM", 42::16-big, 8::32-big, 1::16-big, 0x0112::16-big, 3::16-big, 1::32-big,
      orientation::16-big, 0::16-big, 0::32-big>>
  end

  # --- PNG ---

  defp strip_png(<<@png_signature, rest::binary>> = original, preserve_orientation) do
    case walk_png_chunks(rest, preserve_orientation, {[], nil, false, 0}) do
      {:ok, _chunks, _orientation, false} ->
        {:ok, original}

      {:ok, chunks, orientation, true} ->
        {:ok, assemble_png(chunks, orientation)}

      {:error, _reason} = err ->
        err
    end
  end

  defp strip_png(_bytes, _preserve_orientation), do: {:error, :invalid_image}

  defp walk_png_chunks(_rest, _preserve, {_acc, _orient, _mod, count})
       when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp walk_png_chunks(
         <<length::32-big, type::4-binary, rest::binary>>,
         preserve_orientation,
         {acc, orientation, modified?, count}
       )
       when byte_size(rest) >= length + 4 do
    total_data_and_crc = length + 4
    data = binary_part(rest, 0, length)
    tail = binary_part(rest, total_data_and_crc, byte_size(rest) - total_data_and_crc)
    raw = <<length::32-big, type::binary, binary_part(rest, 0, total_data_and_crc)::binary>>

    cond do
      type == "IEND" and length == 0 ->
        {:ok, Enum.reverse([raw | acc]), orientation, modified? or tail != <<>>}

      type == "IEND" ->
        {:error, :invalid_image}

      type in @png_allowed_chunks ->
        walk_png_chunks(
          tail,
          preserve_orientation,
          {[raw | acc], orientation, modified?, count + 1}
        )

      type == "eXIf" and preserve_orientation and is_nil(orientation) ->
        found = extract_exif_orientation(data)
        walk_png_chunks(tail, preserve_orientation, {acc, found, true, count + 1})

      true ->
        walk_png_chunks(tail, preserve_orientation, {acc, orientation, true, count + 1})
    end
  end

  defp walk_png_chunks(_rest, _preserve, _state), do: {:error, :invalid_image}

  defp assemble_png([ihdr | rest], orientation) when orientation in 2..8 do
    tiff = minimal_orientation_tiff(orientation)
    crc = :erlang.crc32(["eXIf", tiff])
    exif_chunk = <<byte_size(tiff)::32-big, "eXIf", tiff::binary, crc::32-big>>
    IO.iodata_to_binary([@png_signature, ihdr, exif_chunk | rest])
  end

  defp assemble_png(chunks, _orientation) do
    IO.iodata_to_binary([@png_signature | chunks])
  end

  # --- JPEG ---

  defp strip_jpeg(<<0xFF, 0xD8, rest::binary>> = original, preserve_orientation) do
    case walk_jpeg_markers(rest, preserve_orientation, {[], nil, false, 0}) do
      {:ok, _segments, _orientation, false} ->
        {:ok, original}

      {:ok, segments, orientation, true} ->
        {:ok, assemble_jpeg(segments, orientation)}

      {:error, _reason} = err ->
        err
    end
  end

  defp strip_jpeg(_bytes, _preserve_orientation), do: {:error, :invalid_image}

  defp assemble_jpeg([<<0xFF, 0xE0, _::binary>> = app0 | rest], orientation)
       when orientation in 2..8 do
    IO.iodata_to_binary([<<0xFF, 0xD8>>, app0, build_jpeg_exif_app1(orientation) | rest])
  end

  defp assemble_jpeg(segments, orientation) when orientation in 2..8 do
    IO.iodata_to_binary([<<0xFF, 0xD8>>, build_jpeg_exif_app1(orientation) | segments])
  end

  defp assemble_jpeg(segments, _orientation) do
    IO.iodata_to_binary([<<0xFF, 0xD8>> | segments])
  end

  defp build_jpeg_exif_app1(orientation) when orientation in 2..8 do
    tiff = minimal_orientation_tiff(orientation)
    payload = <<"Exif", 0, 0, tiff::binary>>
    <<0xFF, 0xE1, byte_size(payload) + 2::16-big, payload::binary>>
  end

  defp walk_jpeg_markers(_rest, _preserve_orientation, {_acc, _orient, _mod?, count})
       when count >= @max_container_blocks,
       do: {:error, :invalid_image}

  defp walk_jpeg_markers(<<0xFF, rest::binary>>, preserve_orientation, state) do
    walk_jpeg_after_ff(rest, preserve_orientation, state)
  end

  defp walk_jpeg_markers(_rest, _preserve_orientation, _state), do: {:error, :invalid_image}

  defp walk_jpeg_after_ff(_rest, _preserve_orientation, {_acc, _orient, _mod?, count})
       when count >= @max_container_blocks,
       do: {:error, :invalid_image}

  defp walk_jpeg_after_ff(
         <<0xFF, rest::binary>>,
         preserve_orientation,
         {acc, orient, _mod?, count}
       ) do
    walk_jpeg_after_ff(rest, preserve_orientation, {acc, orient, true, count})
  end

  defp walk_jpeg_after_ff(<<0xD9, tail::binary>>, _preserve, {acc, orient, mod?, _count}) do
    {:ok, Enum.reverse([<<0xFF, 0xD9>> | acc]), orient, mod? or tail != <<>>}
  end

  defp walk_jpeg_after_ff(
         <<0xDA, length::16-big, rest::binary>>,
         preserve,
         {acc, orient, mod?, count}
       )
       when length >= 2 and byte_size(rest) >= length - 2 do
    header_len = length - 2
    header = binary_part(rest, 0, header_len)
    scan_rest = binary_part(rest, header_len, byte_size(rest) - header_len)
    segment = <<0xFF, 0xDA, length::16-big, header::binary>>
    walk_jpeg_scan(scan_rest, preserve, {[segment | acc], orient, mod?, count + 1})
  end

  defp walk_jpeg_after_ff(<<0xDA, _rest::binary>>, _preserve, _state) do
    {:error, :invalid_image}
  end

  defp walk_jpeg_after_ff(<<marker, rest::binary>>, preserve, {acc, orient, mod?, count})
       when marker in @jpeg_standalone_markers do
    walk_jpeg_markers(rest, preserve, {[<<0xFF, marker>> | acc], orient, mod?, count + 1})
  end

  defp walk_jpeg_after_ff(
         <<marker, length::16-big, rest::binary>>,
         preserve,
         {acc, orient, mod?, count}
       )
       when length >= 2 and byte_size(rest) >= length - 2 do
    payload_len = length - 2
    payload = binary_part(rest, 0, payload_len)
    tail = binary_part(rest, payload_len, byte_size(rest) - payload_len)
    raw = <<0xFF, marker, length::16-big, payload::binary>>

    {next_acc, next_orient, next_mod?} =
      handle_jpeg_segment(marker, payload, raw, preserve, {acc, orient, mod?})

    walk_jpeg_markers(tail, preserve, {next_acc, next_orient, next_mod?, count + 1})
  end

  defp walk_jpeg_after_ff(_rest, _preserve, _state), do: {:error, :invalid_image}

  defp handle_jpeg_segment(0xE0, payload, raw, _preserve, {acc, orient, mod?}) do
    case sanitize_app0_jfif(payload, raw) do
      {:keep, kept} -> {[kept | acc], orient, mod?}
      {:rewritten, rewritten} -> {[rewritten | acc], orient, true}
      :strip -> {acc, orient, true}
    end
  end

  defp handle_jpeg_segment(0xE1, <<"Exif", 0, 0, _::binary>> = payload, _raw, true, {acc, nil, _}) do
    {acc, extract_exif_orientation(payload), true}
  end

  defp handle_jpeg_segment(
         0xE2,
         <<"ICC_PROFILE", 0, seq::8, total::8, profile_data::binary>>,
         raw,
         _preserve,
         {acc, orient, mod?}
       )
       when seq >= 1 and total >= seq and byte_size(profile_data) > 0 do
    {[raw | acc], orient, mod?}
  end

  defp handle_jpeg_segment(0xEE, <<"Adobe", _::7-binary>>, raw, _preserve, {acc, orient, mod?}) do
    {[raw | acc], orient, mod?}
  end

  defp handle_jpeg_segment(marker, _payload, raw, _preserve, {acc, orient, mod?})
       when marker in @jpeg_kept_markers do
    {[raw | acc], orient, mod?}
  end

  defp handle_jpeg_segment(_marker, _payload, _raw, _preserve, {acc, orient, _mod?}) do
    {acc, orient, true}
  end

  defp sanitize_app0_jfif(
         <<"JFIF", 0, ver_maj::8, ver_min::8, units::8, x_den::16-big, y_den::16-big, x_thumb::8,
           y_thumb::8, _thumb::binary>> = payload,
         raw
       ) do
    if x_thumb == 0 and y_thumb == 0 and byte_size(payload) == 14 do
      {:keep, raw}
    else
      rewritten =
        <<0xFF, 0xE0, 16::16-big, "JFIF", 0, ver_maj::8, ver_min::8, units::8, x_den::16-big,
          y_den::16-big, 0::8, 0::8>>

      {:rewritten, rewritten}
    end
  end

  defp sanitize_app0_jfif(_payload, _raw), do: :strip

  defp walk_jpeg_scan(rest, preserve, {acc, orient, mod?, count}) do
    case :binary.match(rest, <<0xFF>>) do
      :nomatch ->
        {:error, :invalid_image}

      {pos, 1} ->
        chunk = binary_part(rest, 0, pos)
        after_ff = binary_part(rest, pos + 1, byte_size(rest) - pos - 1)
        next_acc = if pos > 0, do: [chunk | acc], else: acc
        handle_scan_ff(after_ff, preserve, {next_acc, orient, mod?, count})
    end
  end

  defp handle_scan_ff(<<0xFF, rest::binary>>, preserve, {acc, orient, _mod?, count}) do
    handle_scan_ff(rest, preserve, {acc, orient, true, count})
  end

  defp handle_scan_ff(<<0x00, rest::binary>>, preserve, {acc, orient, mod?, count}) do
    walk_jpeg_scan(rest, preserve, {[<<0xFF, 0x00>> | acc], orient, mod?, count})
  end

  defp handle_scan_ff(<<marker, rest::binary>>, preserve, {acc, orient, mod?, count})
       when marker in 0xD0..0xD7 do
    walk_jpeg_scan(rest, preserve, {[<<0xFF, marker>> | acc], orient, mod?, count})
  end

  defp handle_scan_ff(<<0xD9, tail::binary>>, _preserve, {acc, orient, mod?, _count}) do
    {:ok, Enum.reverse([<<0xFF, 0xD9>> | acc]), orient, mod? or tail != <<>>}
  end

  defp handle_scan_ff(<<_marker, _::binary>> = after_ff, preserve, state) do
    walk_jpeg_after_ff(after_ff, preserve, state)
  end

  defp handle_scan_ff(<<>>, _preserve, _state), do: {:error, :invalid_image}

  # --- GIF ---

  defp strip_gif(
         <<"GIF", ver::2-binary, "a", _w::16-little, _h::16-little, packed::8, _bg::8, _aspect::8,
           rest::binary>> = original
       )
       when ver in ["87", "89"] do
    gct_bytes = if band(packed, 0x80) != 0, do: 3 * bsl(1, band(packed, 0x07) + 1), else: 0
    header_size = 13 + gct_bytes

    if byte_size(rest) >= gct_bytes do
      header = binary_part(original, 0, header_size)
      blocks = binary_part(rest, gct_bytes, byte_size(rest) - gct_bytes)

      case walk_gif_blocks(blocks, {[], false, 0}) do
        {:ok, _kept, false} -> {:ok, original}
        {:ok, kept, true} -> {:ok, IO.iodata_to_binary([header | kept])}
        {:error, _reason} = err -> err
      end
    else
      {:error, :invalid_image}
    end
  end

  defp strip_gif(_bytes), do: {:error, :invalid_image}

  defp walk_gif_blocks(_rest, {_acc, _mod?, count}) when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp walk_gif_blocks(<<0x3B, tail::binary>>, {acc, mod?, _count}) do
    {:ok, Enum.reverse([<<0x3B>> | acc]), mod? or tail != <<>>}
  end

  defp walk_gif_blocks(
         <<0x2C, _left::16-little, _top::16-little, _w::16-little, _h::16-little, packed::8,
           rest::binary>> = all,
         {acc, mod?, count}
       ) do
    lct_bytes = if band(packed, 0x80) != 0, do: 3 * bsl(1, band(packed, 0x07) + 1), else: 0

    with <<_lct::binary-size(^lct_bytes), _lzw_min::8, subblocks::binary>> <- rest,
         {:ok, tail} <- skip_gif_subblocks(subblocks) do
      slice_len = byte_size(all) - byte_size(tail)
      raw = binary_part(all, 0, slice_len)
      walk_gif_blocks(tail, {[raw | acc], mod?, count + 1})
    else
      _ -> {:error, :invalid_image}
    end
  end

  defp walk_gif_blocks(
         <<0x21, 0xF9, 4, _gce_data::4-binary, 0, tail::binary>> = all,
         {acc, mod?, count}
       ) do
    walk_gif_blocks(tail, {[binary_part(all, 0, 8) | acc], mod?, count + 1})
  end

  defp walk_gif_blocks(<<0x21, 0xF9, rest::binary>>, {acc, _mod?, count}) do
    case skip_gif_subblocks(rest) do
      {:ok, tail} -> walk_gif_blocks(tail, {acc, true, count + 1})
      :error -> {:error, :invalid_image}
    end
  end

  defp walk_gif_blocks(
         <<0x21, 0xFF, 11, app::11-binary, 3, 1, _loop::16-little, 0, tail::binary>> = all,
         {acc, mod?, count}
       )
       when app in ["NETSCAPE2.0", "ANIMEXTS1.0"] do
    walk_gif_blocks(tail, {[binary_part(all, 0, 19) | acc], mod?, count + 1})
  end

  defp walk_gif_blocks(
         <<0x21, 0xFF, 11, app::11-binary, 3, 1, loop::16-little, extra::binary>>,
         {acc, _mod?, count}
       )
       when app in ["NETSCAPE2.0", "ANIMEXTS1.0"] do
    case skip_gif_subblocks(extra) do
      {:ok, tail} ->
        canonical = <<0x21, 0xFF, 11, app::binary, 3, 1, loop::16-little, 0>>
        walk_gif_blocks(tail, {[canonical | acc], true, count + 1})

      :error ->
        {:error, :invalid_image}
    end
  end

  defp walk_gif_blocks(<<0x21, 0xFF, rest::binary>>, {acc, _mod?, count}) do
    case skip_gif_subblocks(rest) do
      {:ok, tail} -> walk_gif_blocks(tail, {acc, true, count + 1})
      :error -> {:error, :invalid_image}
    end
  end

  defp walk_gif_blocks(<<0x21, _label::8, rest::binary>>, {acc, _mod?, count}) do
    case skip_gif_subblocks(rest) do
      {:ok, tail} -> walk_gif_blocks(tail, {acc, true, count + 1})
      :error -> {:error, :invalid_image}
    end
  end

  defp walk_gif_blocks(_rest, _state), do: {:error, :invalid_image}

  defp skip_gif_subblocks(<<0, tail::binary>>), do: {:ok, tail}

  defp skip_gif_subblocks(<<size::8, rest::binary>>) when size > 0 do
    case rest do
      <<_data::binary-size(^size), tail::binary>> -> skip_gif_subblocks(tail)
      _ -> :error
    end
  end

  defp skip_gif_subblocks(_rest), do: :error

  # --- WebP ---

  defp strip_webp(
         <<"RIFF", riff_size::32-little, "WEBP", chunks::binary>> = original,
         preserve_orientation
       ) do
    init = %{vp8x: nil, chunks: [], orient: nil, modified?: false, count: 0}

    case walk_webp_chunks(chunks, preserve_orientation, init) do
      {:ok, state} ->
        finalize_webp(original, riff_size, state)

      {:error, _reason} = err ->
        err
    end
  end

  defp strip_webp(_bytes, _preserve_orientation), do: {:error, :invalid_image}

  defp walk_webp_chunks(<<>>, _preserve, state), do: {:ok, state}

  defp walk_webp_chunks(_rest, _preserve, %{count: count}) when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp walk_webp_chunks(<<fourcc::4-binary, size::32-little, rest::binary>>, preserve, state) do
    with {:ok, payload, tail} <- extract_riff_chunk(rest, size),
         {:ok, next_state} <- handle_webp_chunk(fourcc, size, payload, preserve, state) do
      walk_webp_chunks(tail, preserve, next_state)
    end
  end

  defp walk_webp_chunks(_trailing, _preserve, _state), do: {:error, :invalid_image}

  defp extract_riff_chunk(rest, size) when byte_size(rest) < size, do: {:error, :invalid_image}

  defp extract_riff_chunk(rest, size) do
    payload = binary_part(rest, 0, size)
    remaining = byte_size(rest) - size

    cond do
      rem(size, 2) == 0 -> {:ok, payload, binary_part(rest, size, remaining)}
      remaining == 0 -> {:ok, payload, <<>>}
      true -> {:ok, payload, binary_part(rest, size + 1, remaining - 1)}
    end
  end

  defp handle_webp_chunk("VP8X", 10, payload, _preserve, %{vp8x: nil} = state) do
    {:ok, %{state | vp8x: payload, count: state.count + 1}}
  end

  defp handle_webp_chunk("EXIF", _size, payload, true, %{orient: nil} = state) do
    {:ok,
     %{state | orient: extract_exif_orientation(payload), modified?: true, count: state.count + 1}}
  end

  defp handle_webp_chunk("ANMF", size, payload, _preserve, state) when size >= 16 do
    <<header::16-binary, subchunks::binary>> = payload

    with {:ok, kept_subs, sub_mod?, next_count} <-
           walk_webp_anmf_subchunks(subchunks, {[], false, state.count + 1}) do
      next_payload =
        if sub_mod? do
          IO.iodata_to_binary([header | Enum.map(kept_subs, &encode_riff_chunk/1)])
        else
          payload
        end

      {:ok,
       %{
         state
         | chunks: [{"ANMF", next_payload} | state.chunks],
           modified?: state.modified? or sub_mod?,
           count: next_count
       }}
    end
  end

  defp handle_webp_chunk("ANMF", _size, _payload, _preserve, _state) do
    {:error, :invalid_image}
  end

  defp handle_webp_chunk(fourcc, _size, payload, _preserve, state)
       when fourcc in @webp_kept_chunks do
    {:ok, %{state | chunks: [{fourcc, payload} | state.chunks], count: state.count + 1}}
  end

  defp handle_webp_chunk(_fourcc, _size, _payload, _preserve, state) do
    {:ok, %{state | modified?: true, count: state.count + 1}}
  end

  defp walk_webp_anmf_subchunks(<<>>, {acc, mod?, count}) do
    {:ok, Enum.reverse(acc), mod?, count}
  end

  defp walk_webp_anmf_subchunks(_rest, {_acc, _mod?, count})
       when count >= @max_container_blocks do
    {:error, :invalid_image}
  end

  defp walk_webp_anmf_subchunks(
         <<fourcc::4-binary, size::32-little, rest::binary>>,
         {acc, mod?, count}
       ) do
    with {:ok, sub_payload, tail} <- extract_riff_chunk(rest, size) do
      if fourcc in @webp_anmf_allowed_subchunks do
        walk_webp_anmf_subchunks(tail, {[{fourcc, sub_payload} | acc], mod?, count + 1})
      else
        walk_webp_anmf_subchunks(tail, {acc, true, count + 1})
      end
    end
  end

  defp walk_webp_anmf_subchunks(_trailing, _state), do: {:error, :invalid_image}

  defp finalize_webp(original, riff_size, %{vp8x: vp8x, chunks: rev_chunks} = state) do
    chunks = Enum.reverse(rev_chunks)
    exif_chunk = build_webp_exif_chunk(state.orient)
    {body_iodata, flags_modified?} = build_webp_body(vp8x, chunks, exif_chunk)
    body = IO.iodata_to_binary(body_iodata)
    new_riff_size = 4 + byte_size(body)

    if not state.modified? and not flags_modified? and new_riff_size == riff_size do
      {:ok, original}
    else
      {:ok, <<"RIFF", new_riff_size::32-little, "WEBP", body::binary>>}
    end
  end

  defp build_webp_exif_chunk(orientation) when orientation in 2..8 do
    {"EXIF", minimal_orientation_tiff(orientation)}
  end

  defp build_webp_exif_chunk(_orientation), do: nil

  defp build_webp_body(nil, chunks, _exif_chunk) do
    {Enum.map(chunks, &encode_riff_chunk/1), false}
  end

  defp build_webp_body(
         <<flags::8, reserved::24-little, w_m1::24-little, h_m1::24-little>>,
         chunks,
         exif_chunk
       ) do
    base_flags = band(flags, bnot(@webp_xmp_flag))

    new_flags =
      if exif_chunk do
        bor(base_flags, @webp_exif_flag)
      else
        band(base_flags, bnot(@webp_exif_flag))
      end

    flags_modified? = new_flags != flags

    if new_flags == 0 and is_nil(exif_chunk) and single_simple_webp_chunk?(chunks) do
      {Enum.map(chunks, &encode_riff_chunk/1), true}
    else
      vp8x_chunk =
        {"VP8X", <<new_flags::8, reserved::24-little, w_m1::24-little, h_m1::24-little>>}

      all_chunks = [vp8x_chunk | chunks] ++ List.wrap(exif_chunk)
      {Enum.map(all_chunks, &encode_riff_chunk/1), flags_modified?}
    end
  end

  defp single_simple_webp_chunk?([{fourcc, _payload}]) when fourcc in ["VP8 ", "VP8L"], do: true
  defp single_simple_webp_chunk?(_chunks), do: false

  defp encode_riff_chunk({fourcc, payload}) do
    pad = if rem(byte_size(payload), 2) == 1, do: <<0>>, else: <<>>
    <<fourcc::4-binary, byte_size(payload)::32-little, payload::binary, pad::binary>>
  end
end
