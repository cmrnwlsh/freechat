defmodule Freechat.E2E.ImageFixtures do
  @moduledoc """
  Programmatically generated, genuine decodable image binaries and adversarial
  boundary fixtures for Freechat E2E tests.

  All four allowed image formats (PNG, JPEG, GIF, WebP) plus BMP (disallowed by
  `Freechat.Chat.ImageValidator` even though `ExRatatui.Image` supports it) are
  constructed in pure Elixir and verified decodable by `ExRatatui.Image.new/1`.
  """

  import Bitwise

  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  @doc "Returns a genuine valid 4x4 PNG binary."
  def valid_png, do: valid_png(4, 4)

  @doc "Returns a genuine valid `width` x `height` truecolor RGB PNG binary."
  def valid_png(width, height)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    ihdr = <<width::big-32, height::big-32, 8, 2, 0, 0, 0>>

    raw_scanlines =
      for y <- 0..(height - 1), into: <<>> do
        r = if height == 1, do: 220, else: div(220 * y, height - 1)
        g = 50
        b = 255 - r
        row = :binary.copy(<<r, g, b>>, width)
        <<0, row::binary>>
      end

    idat = :zlib.compress(raw_scanlines)

    @png_signature <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  @doc "Returns a genuine valid 4x4 baseline DCT JPEG (JFIF) binary."
  def valid_jpeg, do: valid_jpeg(4, 4)

  @doc "Returns a genuine valid `width` x `height` (1..8 x 1..8) baseline DCT JPEG binary."
  def valid_jpeg(width, height)
      when is_integer(width) and width in 1..8 and is_integer(height) and height in 1..8 do
    soi = <<0xFF, 0xD8>>
    app0 = <<0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0>>
    dqt = <<0xFF, 0xDB, 0, 67, 0>> <> :binary.copy(<<1>>, 64)
    sof0 = <<0xFF, 0xC0, 0, 11, 8, height::big-16, width::big-16, 1, 1, 0x11, 0>>

    huff_counts = <<1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0>>
    dht_dc = <<0xFF, 0xC4, 0, 20, 0x00>> <> huff_counts <> <<0x00>>
    dht_ac = <<0xFF, 0xC4, 0, 20, 0x10>> <> huff_counts <> <<0x00>>
    sos = <<0xFF, 0xDA, 0, 8, 1, 1, 0x00, 0, 63, 0>>

    # 1 MCU: DC diff 0 (bit 0) + AC EOB (bit 0) + six 1-bit padding bits
    scan_data = <<0x3F>>
    eoi = <<0xFF, 0xD9>>

    soi <> app0 <> dqt <> sof0 <> dht_dc <> dht_ac <> sos <> scan_data <> eoi
  end

  @doc "Returns a genuine valid 4x4 GIF89a binary."
  def valid_gif, do: valid_gif(4, 4)

  @doc "Returns a genuine valid `width` x `height` GIF89a binary."
  def valid_gif(width, height)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    header = "GIF89a"
    # Global Color Table flag (0x80) + size 3 => 2^(3+1) = 16 palette entries (48 bytes)
    lsd = <<width::little-16, height::little-16, 0x83, 0, 0>>

    gct =
      for i <- 0..15, into: <<>> do
        r = div(220 * i, 15)
        g = 50
        b = 255 - r
        <<r, g, b>>
      end

    img_desc = <<0x2C, 0::little-16, 0::little-16, width::little-16, height::little-16, 0x00>>

    pixels =
      for y <- 0..(height - 1), _x <- 0..(width - 1) do
        if height == 1, do: 0, else: div(15 * y, height - 1)
      end

    # Minimum LZW code size = 4 => initial width = 5 bits (Clear=16, EOI=17).
    # Emitting Clear every 2 pixels guarantees the dictionary never exceeds 18,
    # keeping every emitted code strictly 5 bits wide.
    codes =
      pixels
      |> Enum.chunk_every(2)
      |> Enum.flat_map(fn chunk -> [16 | chunk] end)
      |> Kernel.++([17])

    lzw_bytes = pack_lsb_bits(Enum.map(codes, &{&1, 5}))
    sub_blocks = gif_sub_blocks(lzw_bytes)

    header <> lsd <> gct <> img_desc <> <<4>> <> sub_blocks <> <<0x00, 0x3B>>
  end

  @doc "Returns a genuine valid 4x4 lossless WebP (VP8L) binary."
  def valid_webp, do: valid_webp(4, 4)

  @doc "Returns a genuine valid `width` x `height` lossless WebP (VP8L) binary."
  def valid_webp(width, height)
      when is_integer(width) and width in 1..16_384 and is_integer(height) and height in 1..16_384 do
    # 5 single-symbol Huffman trees (Green, Red, Blue, Alpha, Distance) => 0 bits/pixel
    prefix_trees =
      Enum.flat_map([180, 60, 220, 255, 0], fn symbol ->
        [{1, 1}, {0, 1}, {1, 1}, {symbol, 8}]
      end)

    bitstream =
      [
        {width - 1, 14},
        {height - 1, 14},
        {0, 1},
        {0, 3},
        {0, 1},
        {0, 1},
        {0, 1}
      ] ++ prefix_trees

    vp8l_payload = <<0x2F>> <> pack_lsb_bits(bitstream)
    pad = if rem(byte_size(vp8l_payload), 2) == 1, do: <<0>>, else: <<>>
    vp8l_chunk = <<"VP8L", byte_size(vp8l_payload)::little-32, vp8l_payload::binary, pad::binary>>

    <<"RIFF", 4 + byte_size(vp8l_chunk)::little-32, "WEBP", vp8l_chunk::binary>>
  end

  @doc "Returns a genuine valid 4x4 uncompressed 24-bit Windows BMP binary."
  def valid_bmp, do: valid_bmp(4, 4)

  @doc "Returns a genuine valid `width` x `height` 24-bit Windows BMP binary."
  def valid_bmp(width, height)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    row_raw = width * 3
    row_padded = div(row_raw + 3, 4) * 4
    pad = :binary.copy(<<0>>, row_padded - row_raw)

    pixel_data =
      for y <- 0..(height - 1), into: <<>> do
        row =
          for x <- 0..(width - 1), into: <<>> do
            if rem(x + y, 2) == 0, do: <<90, 60, 220>>, else: <<240, 180, 50>>
          end

        row <> pad
      end

    pixel_size = byte_size(pixel_data)
    file_size = 14 + 40 + pixel_size

    file_header = <<"BM", file_size::little-32, 0::little-16, 0::little-16, 54::little-32>>

    dib_header =
      <<40::little-32, width::little-signed-32, height::little-signed-32, 1::little-16,
        24::little-16, 0::little-32, pixel_size::little-32, 2835::little-signed-32,
        2835::little-signed-32, 0::little-32, 0::little-32>>

    file_header <> dib_header <> pixel_data
  end

  @doc "Returns an SVG payload containing an embedded `<script>` tag (must be rejected)."
  def valid_svg do
    """
    <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16">
      <rect width="16" height="16" fill="#ff0000" />
      <script>alert('xss')</script>
    </svg>
    """
    |> String.trim()
  end

  @doc "Returns an HTML document suitable for testing spoofed `.png` / `image/png` uploads."
  def html_polyglot do
    "<!DOCTYPE html><html><body><script>alert('polyglot')</script></body></html>"
  end

  @doc "Returns a binary with valid PNG signature and 2x2 IHDR but corrupt IDAT payload."
  def corrupt_png do
    ihdr = <<2::big-32, 2::big-32, 8, 2, 0, 0, 0>>

    @png_signature <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", <<0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03>>) <>
      png_chunk("IEND", <<>>)
  end

  @doc """
  Returns a tiny PNG binary whose valid IHDR header declares 5000x5000 pixels,
  triggering pure-Elixir header dimension guards without allocating huge RAM.
  """
  def oversized_dimensions_png, do: oversized_dimensions_png(5_000, 5_000)

  @doc """
  Returns a tiny PNG binary whose valid IHDR header declares `width` x `height`.
  """
  def oversized_dimensions_png(width, height)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    ihdr = <<width::big-32, height::big-32, 8, 2, 0, 0, 0>>
    tiny_idat = :zlib.compress(<<0, 0, 0, 0>>)

    @png_signature <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", tiny_idat) <>
      png_chunk("IEND", <<>>)
  end

  @doc "Returns a valid-structure PNG padded beyond the 5,000,000-byte default limit."
  def oversized_bytes_png, do: oversized_bytes_png(5_000_100)

  @doc "Returns a valid-structure 2x2 PNG whose total byte size equals `target_bytes`."
  def oversized_bytes_png(target_bytes) when is_integer(target_bytes) and target_bytes > 200 do
    ihdr = <<2::big-32, 2::big-32, 8, 2, 0, 0, 0>>
    raw_scanlines = <<0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 0>>
    idat_chunk = png_chunk("IDAT", :zlib.compress(raw_scanlines))
    ihdr_chunk = png_chunk("IHDR", ihdr)
    iend_chunk = png_chunk("IEND", <<>>)

    base_size =
      byte_size(@png_signature) + byte_size(ihdr_chunk) + byte_size(idat_chunk) +
        byte_size(iend_chunk)

    # tEXt chunk overhead: 4 (len) + 4 ("tEXt") + 4 (CRC) + 4 ("Pad\0") = 16 bytes
    pad_len = max(target_bytes - base_size - 16, 1)
    text_data = <<"Pad", 0>> <> :binary.copy(<<"A">>, pad_len)
    text_chunk = png_chunk("tEXt", text_data)

    @png_signature <> ihdr_chunk <> text_chunk <> idat_chunk <> iend_chunk
  end

  @doc "Returns an empty binary."
  def empty_bytes, do: <<>>

  defp png_chunk(type, data) when byte_size(type) == 4 and is_binary(data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::big-32, type::binary, data::binary, crc::big-32>>
  end

  defp pack_lsb_bits(items) do
    {acc, bit_buf, bit_count} =
      Enum.reduce(items, {<<>>, 0, 0}, fn {value, width}, {bytes, buf, count} ->
        mask = (1 <<< width) - 1
        new_buf = buf ||| (value &&& mask) <<< count
        flush_lsb_bytes(bytes, new_buf, count + width)
      end)

    if bit_count > 0 do
      acc <> <<bit_buf &&& 0xFF>>
    else
      acc
    end
  end

  defp flush_lsb_bytes(bytes, buf, count) when count >= 8 do
    flush_lsb_bytes(bytes <> <<buf &&& 0xFF>>, buf >>> 8, count - 8)
  end

  defp flush_lsb_bytes(bytes, buf, count), do: {bytes, buf, count}

  defp gif_sub_blocks(<<>>), do: <<>>

  defp gif_sub_blocks(bytes) when byte_size(bytes) <= 255 do
    <<byte_size(bytes), bytes::binary>>
  end

  defp gif_sub_blocks(<<chunk::binary-size(255), rest::binary>>) do
    <<255, chunk::binary, gif_sub_blocks(rest)::binary>>
  end
end
