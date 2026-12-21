defmodule Freechat.Chat.ImageValidatorTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Freechat.Chat.ImageValidator

  @png_3x2_b64 """
  iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP8zwAFTDAGAwATKQED8NgHhAAAAABJRU5ErkJggg==
  """

  @jpeg_sof0_3x2_b64 """
  /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIs
  IxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAACAAMBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcI
  CQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcY
  GRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKj
  pKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==
  """

  @jpeg_sof2_5x3_b64 """
  /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIs
  IxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wgALCAADAAUBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQAA
  AAF//8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABBQJ//8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQAG
  PwJ//8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPyF//9oACAEBAAAAEH//xAAUEAEAAAAAAAAAAAAAAAAA
  AAAA/9oACAEBAAE/EH//2Q==
  """

  @gif87a_11x5_b64 "R0lGODdhCwAFAIAAAAAAAAAAACwAAAAACwAFAAAIDgABCBxIsKDBgwgTKgwIADs="

  @gif89a_9x4_b64 """
  R0lGODlhCQAEAIEAAP8AAAAAAAAAAAAAACH5BAEAAAAALAAAAAAJAAQAAAgMAAEIHEiwoMGDCAMCADs=
  """

  @webp_vp8_3x2_b64 """
  UklGRjYAAABXRUJQVlA4ICoAAADwAQCdASoDAAIAAUAmJaACdLoB+AAETAAA/ttR//G7IVD7ef++9AbwMAA=
  """

  @webp_vp8l_29x19_b64 "UklGRh4AAABXRUJQVlA4TBEAAAAvHIAEAAdQiirUo/+BiOh/AAA="

  @webp_vp8l_300x500_b64 """
  UklGRioAAABXRUJQVlA4TB0AAAAvK8F8AAdQiirUo/8BAUnS//9kRP8z/vOf//xfRwA=
  """

  @webp_vp8x_3x2_b64 """
  UklGRlAAAABXRUJQVlA4WAoAAAAQAAAAAgAAAQAAQUxQSAcAAAAAgICAgICAAFZQOCAiAAAAcAEAnQEqAwACAAFA
  JiWUAnQBQAAA/vw3gVf31Og+K+AAAA==
  """

  @webp_vp8x_exif_300x200_b64 """
  UklGRlgAAABXRUJQVlA4WAoAAAAIAAAAKwEAxwAAVlA4TBgAAAAvK8ExAAdQiirUo/8BAEX6/58i+p/6/zVFWElG
  GgAAAE1NACoAAAAIAAEBEgADAAAAAQAGAAAAAAAA
  """

  @bmp_4x3_b64 """
  Qk1aAAAAAAAAADYAAAAoAAAABAAAAAMAAAABABgAAAAAACQAAADEDgAAxA4AAAAAAAAAAAAAAAD/AAD/AAD/AAD/
  AAD/AAD/AAD/AAD/AAD/AAD/AAD/AAD/
  """

  defp decode_b64(encoded), do: Base.decode64!(encoded, ignore: :whitespace)

  defp expected_sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  describe "validate/2 valid formats" do
    test "validates PNG, JPEG (SOF0/SOF2), GIF (87a/89a), and WebP (VP8/VP8L/VP8X) with exact metadata" do
      cases = [
        {@png_3x2_b64, "image/png", 73, 3, 2,
         "e3912111240cc23d3907176b114871cb7c9c47e3f55202afa61554de07f4baa9"},
        {@jpeg_sof0_3x2_b64, "image/jpeg", 331, 3, 2,
         "39c92e7bee61e94e59d41a59f5167e5fa15880dc75d329d7974e83014ec5ff88"},
        {@jpeg_sof2_5x3_b64, "image/jpeg", 280, 5, 3,
         "54462b9739048f9d910f2043ca4e501fc0d16ed1304d8e2683e2b72dd325ef24"},
        {@gif87a_11x5_b64, "image/gif", 47, 11, 5,
         "1c0797bc8d240b6fecdfe5d0f4de8f509a65dc12c5b06e673b291ab49435d167"},
        {@gif89a_9x4_b64, "image/gif", 59, 9, 4,
         "13caee16b99ab5d3fd458d9902b563133cbca44c53fdbb970a6ec99a95924a88"},
        {@webp_vp8_3x2_b64, "image/webp", 62, 3, 2,
         "fbd818ca100a7757b92011560b9583cce112d46955f35166a96028a3425f682c"},
        {@webp_vp8l_29x19_b64, "image/webp", 38, 29, 19,
         "b5b574a067ac04aa24602f68896d29d0f88aa048550e846a086493d429e307a6"},
        {@webp_vp8l_300x500_b64, "image/webp", 50, 300, 500,
         "d46d6301907fd900316fd6d02990994bda140631b68ccbc1eb579cc41a7a651d"},
        {@webp_vp8x_3x2_b64, "image/webp", 88, 3, 2,
         "ad9faf79e38e324c6b4e46878385e6860c8c617d98b9301e417cebfceca96879"},
        {@webp_vp8x_exif_300x200_b64, "image/webp", 96, 300, 200,
         "62b79cbbd73cab1ecd8c376858027a92d786a4e57f5335b018bf74749308b560"}
      ]

      for {b64, content_type, size, width, height, sha256} <- cases do
        bytes = decode_b64(b64)

        assert {:ok,
                %{
                  content_type: ^content_type,
                  byte_size: ^size,
                  width: ^width,
                  height: ^height,
                  sha256: ^sha256
                }} = ImageValidator.validate(bytes)
      end
    end

    test "validates a real multi-KB PNG asset" do
      bytes = File.read!("deps/ex_ratatui/assets/logo.png")
      expected_hash = expected_sha256(bytes)

      assert {:ok,
              %{
                content_type: "image/png",
                byte_size: size,
                width: 871,
                height: 1121,
                sha256: ^expected_hash
              }} = ImageValidator.validate(bytes)

      assert size == byte_size(bytes)
    end

    test "skips JPEG APP1 embedded thumbnail SOF0 and 0xFF fill bytes to read main dimensions" do
      <<0xFF, 0xD8, rest::binary>> = decode_b64(@jpeg_sof0_3x2_b64)

      fake_thumb =
        <<0xFF, 0xD8, 0xFF, 0xC0, 11::16-big, 8, 4::16-big, 4::16-big, 1, 1, 0x11, 0, 0xFF, 0xD9>>

      app1_payload = <<"Exif\0\0", fake_thumb::binary>>
      app1_segment = <<0xFF, 0xE1, byte_size(app1_payload) + 2::16-big, app1_payload::binary>>

      jpeg_with_thumb = <<0xFF, 0xD8, app1_segment::binary, 0xFF, 0xFF, rest::binary>>

      assert {:ok, %{content_type: "image/jpeg", width: 3, height: 2}} =
               ImageValidator.validate(jpeg_with_thumb)
    end
  end

  describe "validate/2 empty, non-binary, and byte-size checks" do
    test "returns :empty for empty binary even when max_bytes is 0" do
      assert {:error, :empty} = ImageValidator.validate(<<>>)
      assert {:error, :empty} = ImageValidator.validate(<<>>, max_bytes: 0)
    end

    test "returns :invalid_image for non-binary inputs or non-keyword options" do
      png = decode_b64(@png_3x2_b64)

      for invalid <- [nil, 123, :atom, %{}, ~c"abc"] do
        assert {:error, :invalid_image} = ImageValidator.validate(invalid)
      end

      assert {:error, :invalid_image} = ImageValidator.validate(png, :not_a_list)
      assert {:error, :invalid_image} = ImageValidator.validate(png, [:not_a_keyword])
    end

    test "enforces max_bytes before format detection and accepts exact boundary" do
      png = decode_b64(@png_3x2_b64)
      size = byte_size(png)

      assert {:ok, %{byte_size: ^size}} = ImageValidator.validate(png, max_bytes: size)
      assert {:error, :too_large} = ImageValidator.validate(png, max_bytes: size - 1)

      # Oversized non-image fails as :too_large before magic-byte sniffing
      assert {:error, :too_large} =
               ImageValidator.validate(String.duplicate("x", 101), max_bytes: 100)
    end
  end

  describe "validate/2 unsupported formats" do
    test "rejects SVG, HTML, BMP, TIFF, ICO, and arbitrary text with :unsupported_format" do
      bmp = decode_b64(@bmp_4x3_b64)

      # Confirm the Rust NIF itself decodes BMP so our magic-byte allowlist is proven load-bearing
      assert {:ok, _bmp_img} = ExRatatui.Image.new(bmp)

      unsupported = [
        ~s(<svg xmlns="http://www.w3.org/2000/svg"></svg>),
        ~s(<?xml version="1.0"?><svg></svg>),
        "<!DOCTYPE html><html><body>hi</body></html>",
        bmp,
        <<"II", 42::16-little, 8::32-little>>,
        <<"MM", 42::16-big, 8::32-big>>,
        <<0, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0, 32, 0>>,
        "hello world",
        <<1, 2>>
      ]

      for payload <- unsupported do
        assert {:error, :unsupported_format} = ImageValidator.validate(payload)
      end
    end
  end

  describe "validate/2 pre-decode decompression bomb protection" do
    test "rejects oversized PNG, GIF (LSD and sub-frame), WebP (VP8/VP8L/VP8X), and JPEG (SOF0/SOF2) headers" do
      png_bomb =
        <<137, 80, 78, 71, 13, 10, 26, 10, 13::32-big, "IHDR", 4097::32-big, 1::32-big, 8, 2, 0,
          0, 0, 0::32>>

      png_pixel_bomb =
        <<137, 80, 78, 71, 13, 10, 26, 10, 13::32-big, "IHDR", 4000::32-big, 4000::32-big, 8, 2,
          0, 0, 0, 0::32>>

      gif_bomb = <<"GIF89a", 4097::16-little, 10::16-little, 0, 0, 0, 0x3B>>

      gif_frame_bomb =
        <<"GIF89a", 10::16-little, 10::16-little, 0, 0, 0, 0x2C, 0::16-little, 0::16-little,
          4097::16-little, 10::16-little, 0, 8, 0, 0x3B>>

      vp8_bomb =
        <<"RIFF", 22::32-little, "WEBP", "VP8 ", 10::32-little, 0x10, 0x00, 0x00, 0x9D, 0x01,
          0x2A, 4097::16-little, 10::16-little>>

      vp8l_bits = bor(4096, bsl(9, 14))

      vp8l_bomb =
        <<"RIFF", 18::32-little, "WEBP", "VP8L", 5::32-little, 0x2F, vp8l_bits::32-little, 0>>

      vp8x_bomb =
        <<"RIFF", 22::32-little, "WEBP", "VP8X", 10::32-little, 0::32-little, 4096::24-little,
          9::24-little>>

      jpeg_sof0_bomb =
        <<0xFF, 0xD8, 0xFF, 0xC0, 11::16-big, 8, 10::16-big, 4097::16-big, 1, 1, 0x11, 0>>

      jpeg_sof2_bomb =
        <<0xFF, 0xD8, 0xFF, 0xC2, 11::16-big, 8, 4097::16-big, 10::16-big, 1, 1, 0x11, 0>>

      for bomb <- [
            png_bomb,
            gif_bomb,
            gif_frame_bomb,
            vp8_bomb,
            vp8l_bomb,
            vp8x_bomb,
            jpeg_sof0_bomb,
            jpeg_sof2_bomb
          ] do
        assert {:error, :dimensions_too_large} = ImageValidator.validate(bomb)
      end

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(png_pixel_bomb, max_pixels: 1000)
    end

    test "respects custom max_dimension and max_pixels options" do
      webp = decode_b64(@webp_vp8l_300x500_b64)

      assert {:error, :dimensions_too_large} = ImageValidator.validate(webp, max_dimension: 100)
      assert {:error, :dimensions_too_large} = ImageValidator.validate(webp, max_pixels: 100_000)

      assert {:ok, %{width: 300, height: 500}} =
               ImageValidator.validate(webp, max_dimension: 500, max_pixels: 150_000)
    end

    test "rejects malformed or non-positive explicit opts before NIF decode even on bombs" do
      handler_id = {:image_validator_test_decode_spy, make_ref()}
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:ex_ratatui, :image, :decode, :start],
          fn _event, _measurements, _meta, pid -> send(pid, :nif_decode_started) end,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      png = decode_b64(@png_3x2_b64)
      webp = decode_b64(@webp_vp8l_300x500_b64)

      png_bomb =
        <<137, 80, 78, 71, 13, 10, 26, 10, 13::32-big, "IHDR", 5000::32-big, 5000::32-big, 8, 2,
          0, 0, 0, 0::32>>

      invalid_opts_cases = [
        [max_dimension: nil],
        [max_dimension: :bad],
        [max_dimension: :infinity],
        [max_dimension: "100"],
        [max_dimension: 0],
        [max_dimension: -5],
        [max_pixels: nil],
        [max_pixels: :bad],
        [max_pixels: :infinity],
        [max_pixels: "100"],
        [max_pixels: 0],
        [max_pixels: -5],
        [max_bytes: -1],
        [max_bytes: :bad],
        [max_bytes: nil],
        [max_bytes: "100"],
        [max_dimension: nil, max_pixels: nil]
      ]

      for payload <- [png_bomb, webp, png], opts <- invalid_opts_cases do
        assert {:error, :invalid_image} = ImageValidator.validate(payload, opts)
      end

      assert {:error, :too_large} = ImageValidator.validate(png, max_bytes: 0)
      refute_received :nif_decode_started
    end
  end

  describe "validate/2 malformed, truncated, and parser-hardening edge cases" do
    test "rejects malformed and truncated PNGs" do
      png_sig = <<137, 80, 78, 71, 13, 10, 26, 10>>

      malformed_pngs = [
        <<png_sig::binary, 13::32-big, "IHDR", 0::32-big, 10::32-big, 8, 2, 0, 0, 0, 0::32>>,
        <<png_sig::binary, 13::32-big, "IHDR", 10::32-big, 0::32-big, 8, 2, 0, 0, 0, 0::32>>,
        <<png_sig::binary, 12::32-big, "IHDR", 3::32-big, 2::32-big, 8, 2, 0, 0, 0, 0::32>>,
        <<png_sig::binary, 4::32-big, "tEXt", "abcd", 0::32>>,
        <<png_sig::binary, 13::32-big, "IHDR", 3::32-big, 2::32-big, 8, 2, 0, 0, 0, 0::32>>
      ]

      for payload <- malformed_pngs do
        assert {:error, :invalid_image} = ImageValidator.validate(payload)
      end
    end

    test "rejects malformed and truncated GIFs" do
      malformed_gifs = [
        <<"GIF89a", 0::16-little, 10::16-little, 0, 0, 0, 0x3B>>,
        <<"GIF89a", 10::16-little, 0::16-little, 0, 0, 0, 0x3B>>,
        <<"GIF89a", 10::16-little>>,
        <<"GIF89a", 10::16-little, 10::16-little>>,
        <<"GIF89a", 10::16-little, 10::16-little, 0, 0, 0, 0x3B>>
      ]

      for payload <- malformed_gifs do
        assert {:error, :invalid_image} = ImageValidator.validate(payload)
      end
    end

    test "rejects malformed WebP chunks including O(1) 0xFFFFFFFF chunk skip" do
      vp8l_bad_ver = bor(bor(2, bsl(1, 14)), bsl(1, 29))
      vp8l_valid_bits = bor(2, bsl(1, 14))

      malformed_webps = [
        # VP8 interframe (bit 0 == 1)
        <<"RIFF", 22::32-little, "WEBP", "VP8 ", 10::32-little, 0x11, 0x00, 0x00, 0x9D, 0x01,
          0x2A, 3::16-little, 2::16-little>>,
        # VP8 bad start code
        <<"RIFF", 22::32-little, "WEBP", "VP8 ", 10::32-little, 0x10, 0x00, 0x00, 0x00, 0x00,
          0x00, 3::16-little, 2::16-little>>,
        # VP8L bad signature byte (!= 0x2F)
        <<"RIFF", 18::32-little, "WEBP", "VP8L", 5::32-little, 0x00, vp8l_valid_bits::32-little,
          0>>,
        # VP8L non-zero version bits
        <<"RIFF", 18::32-little, "WEBP", "VP8L", 5::32-little, 0x2F, vp8l_bad_ver::32-little, 0>>,
        # VP8X chunk size != 10
        <<"RIFF", 21::32-little, "WEBP", "VP8X", 9::32-little, 0::32-little, 2::24-little,
          1::24-little>>,
        # Unknown chunk with huge 0xFFFFFFFF size (must reject in O(1))
        <<"RIFF", 20::32-little, "WEBP", "JUNK", 0xFFFFFFFF::32-little, "abcd">>,
        # Valid VP8L header with truncated body
        <<"RIFF", 18::32-little, "WEBP", "VP8L", 5::32-little, 0x2F, vp8l_valid_bits::32-little,
          0>>
      ]

      for payload <- malformed_webps do
        assert {:error, :invalid_image} = ImageValidator.validate(payload)
      end
    end

    test "rejects malformed JPEGs and safely skips DHT/JPG/DAC before SOF" do
      malformed_jpegs = [
        # Segment length 0 and 1 (must not infinite-loop)
        <<0xFF, 0xD8, 0xFF, 0xE0, 0::16-big, 0xFF, 0xD9>>,
        <<0xFF, 0xD8, 0xFF, 0xE0, 1::16-big, 0xFF, 0xD9>>,
        # SOS / EOI / 0xFF 0x00 before SOF
        <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, 0xFF, 0xD9>>,
        <<0xFF, 0xD8, 0xFF, 0xD9>>,
        <<0xFF, 0xD8, 0xFF, 0x00, 0xFF, 0xD9>>,
        # SOF0 with height = 0 (DNL)
        <<0xFF, 0xD8, 0xFF, 0xC0, 11::16-big, 8, 0::16-big, 10::16-big, 1, 1, 0x11, 0>>,
        # Truncated JPEG after valid 3x2 SOF0
        <<0xFF, 0xD8, 0xFF, 0xC0, 11::16-big, 8, 2::16-big, 3::16-big, 1, 1, 0x11, 0>>
      ]

      for payload <- malformed_jpegs do
        assert {:error, :invalid_image} = ImageValidator.validate(payload)
      end

      # DHT (0xC4), JPG (0xC8), and DAC (0xCC) are skipped rather than treated as SOF markers
      non_sof_prefix =
        <<0xFF, 0xD8, 0xFF, 0xC4, 4::16-big, 0, 0, 0xFF, 0xC8, 4::16-big, 0, 0, 0xFF, 0xCC,
          4::16-big, 0, 0>>

      trailing_sof0_bomb =
        <<0xFF, 0xC0, 11::16-big, 8, 10::16-big, 4097::16-big, 1, 1, 0x11, 0>>

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(non_sof_prefix <> trailing_sof0_bomb)
    end

    test "rejects 100 KB JPEG 0xFF fill-byte payload in linear time" do
      fill_jpeg = <<0xFF, 0xD8>> <> :binary.copy(<<0xFF>>, 100_000) <> <<0xD9>>

      {elapsed_us, result} = :timer.tc(fn -> ImageValidator.validate(fill_jpeg) end)

      assert {:error, :invalid_image} = result
      assert elapsed_us < 200_000
    end
  end

  describe "validate/2 application config integration" do
    test "uses :max_image_upload_bytes app env by default and lets opts override it" do
      prev = Application.get_env(:freechat, :max_image_upload_bytes)

      on_exit(fn ->
        if is_nil(prev) do
          Application.delete_env(:freechat, :max_image_upload_bytes)
        else
          Application.put_env(:freechat, :max_image_upload_bytes, prev)
        end
      end)

      png = decode_b64(@png_3x2_b64)
      Application.put_env(:freechat, :max_image_upload_bytes, 50)

      assert {:error, :too_large} = ImageValidator.validate(png)
      assert {:ok, %{width: 3, height: 2}} = ImageValidator.validate(png, max_bytes: 100)
    end

    test "falls back to 5_000_000 when :max_image_upload_bytes app env is invalid or negative" do
      prev = Application.get_env(:freechat, :max_image_upload_bytes)

      on_exit(fn ->
        if is_nil(prev) do
          Application.delete_env(:freechat, :max_image_upload_bytes)
        else
          Application.put_env(:freechat, :max_image_upload_bytes, prev)
        end
      end)

      png = decode_b64(@png_3x2_b64)
      oversized = :binary.copy(<<0>>, 5_000_001)

      for bad_env <- [:bad, "bad", -1, -100, nil] do
        Application.put_env(:freechat, :max_image_upload_bytes, bad_env)

        assert {:ok, %{width: 3, height: 2}} = ImageValidator.validate(png)
        assert {:error, :too_large} = ImageValidator.validate(oversized)
      end
    end
  end

  describe "validate/2 WebP RIFF inner-chunk dimension bomb hardening (T5-W5)" do
    defp build_riff_webp(chunks_iodata) do
      chunks = IO.iodata_to_binary(chunks_iodata)
      <<"RIFF", byte_size(chunks) + 4::32-little, "WEBP", chunks::binary>>
    end

    defp riff_chunk(fourcc, payload) do
      pad = if rem(byte_size(payload), 2) == 1, do: <<0>>, else: <<>>
      <<fourcc::4-binary, byte_size(payload)::32-little, payload::binary, pad::binary>>
    end

    test "rejects VP8X containers hiding oversized VP8/VP8L/ANMF/nested chunks before NIF decode while preserving valid VP8X+odd ALPH" do
      handler_id = {:t5_webp_nif_spy, make_ref()}
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:ex_ratatui, :image, :decode, :start],
          fn _ev, _meas, _meta, pid -> send(pid, :nif_decode_started) end,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      vp8x_10x10 = riff_chunk("VP8X", <<0::32-little, 9::24-little, 9::24-little>>)

      vp8_bomb =
        riff_chunk("VP8 ", <<0x10, 0, 0, 0x9D, 0x01, 0x2A, 5000::16-little, 5000::16-little>>)

      vp8l_bomb_bits = bor(4999, bsl(4999, 14))
      vp8l_bomb = riff_chunk("VP8L", <<0x2F, vp8l_bomb_bits::32-little, 0>>)

      anmf_header_bomb =
        riff_chunk(
          "ANMF",
          <<0::24-little, 0::24-little, 4999::24-little, 4999::24-little, 10::24-little, 0::8>>
        )

      anmf_nested_vp8l_bomb =
        riff_chunk(
          "ANMF",
          <<0::24-little, 0::24-little, 9::24-little, 9::24-little, 10::24-little, 0::8,
            vp8l_bomb::binary>>
        )

      odd_alph = riff_chunk("ALPH", <<1, 2, 3, 4, 5, 6, 7>>)

      for bomb <- [
            build_riff_webp([vp8x_10x10, vp8_bomb]),
            build_riff_webp([vp8x_10x10, vp8l_bomb]),
            build_riff_webp([vp8x_10x10, anmf_header_bomb]),
            build_riff_webp([vp8x_10x10, anmf_nested_vp8l_bomb]),
            build_riff_webp([vp8x_10x10, odd_alph, vp8_bomb])
          ] do
        assert {:error, :dimensions_too_large} = ImageValidator.validate(bomb)
      end

      # Truncated non-VP8X VP8 claiming 100 bytes with only 12 bytes, and nested ANMF inside ANMF
      truncated_vp8 =
        <<"RIFF", 24::32-little, "WEBP", "VP8 ", 100::32-little, 0x10, 0, 0, 0x9D, 0x01, 0x2A,
          3::16-little, 2::16-little, 0, 0>>

      nested_anmf =
        build_riff_webp([
          vp8x_10x10,
          riff_chunk(
            "ANMF",
            <<0::24-little, 0::24-little, 9::24-little, 9::24-little, 10::24-little, 0::8,
              anmf_header_bomb::binary>>
          )
        ])

      assert {:error, :invalid_image} = ImageValidator.validate(truncated_vp8)
      assert {:error, :invalid_image} = ImageValidator.validate(nested_anmf)
      refute_received :nif_decode_started

      # Valid VP8X + odd-length ALPH (7 bytes + 1 pad) + VP8 3x2 still decodes cleanly
      assert {:ok, %{content_type: "image/webp", width: 3, height: 2}} =
               ImageValidator.validate(decode_b64(@webp_vp8x_3x2_b64))
    end
  end
end
