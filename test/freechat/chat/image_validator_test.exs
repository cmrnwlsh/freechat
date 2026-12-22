defmodule Freechat.Chat.ImageValidatorTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Freechat.Chat.{ImageSanitizer, ImageValidator}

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

  describe "stricter JPEG SOF-to-SOS validation" do
    test "rejects duplicate/oversized SOF, bad Lf, missing SOS, nested SOI, and >512 segments before NIF decode" do
      handler_id = {:jpeg_sof_sos_spy, make_ref()}
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:ex_ratatui, :image, :decode, :start],
          fn _ev, _meas, _meta, pid -> send(pid, :nif_decode_started) end,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      small_sof = <<0xFF, 0xC0, 11::16-big, 8, 2::16-big, 3::16-big, 1, 1, 0x11, 0>>
      big_sof = <<0xFF, 0xC0, 11::16-big, 8, 2::16-big, 4097::16-big, 1, 1, 0x11, 0>>
      sos = <<0xFF, 0xDA, 8::16-big, 1, 1, 0, 0, 63, 0, 0x3F, 0xFF, 0xD9>>

      # Second SOF that is oversized returns :dimensions_too_large before NIF decode
      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(
                 <<0xFF, 0xD8, small_sof::binary, big_sof::binary, sos::binary>>
               )

      # Duplicate valid SOF before SOS
      assert {:error, :invalid_image} =
               ImageValidator.validate(
                 <<0xFF, 0xD8, small_sof::binary, small_sof::binary, sos::binary>>
               )

      # Invalid Lf != 8 + 3 * Nf (length 12 for 1 component)
      bad_lf_sof = <<0xFF, 0xC0, 12::16-big, 8, 2::16-big, 3::16-big, 1, 1, 0x11, 0, 0>>

      assert {:error, :invalid_image} =
               ImageValidator.validate(<<0xFF, 0xD8, bad_lf_sof::binary, sos::binary>>)

      # Valid SOF followed by EOI without SOS
      assert {:error, :invalid_image} =
               ImageValidator.validate(<<0xFF, 0xD8, small_sof::binary, 0xFF, 0xD9>>)

      # Nested SOI (0xFF 0xD8) before SOS
      assert {:error, :invalid_image} =
               ImageValidator.validate(<<0xFF, 0xD8, 0xFF, 0xD8, small_sof::binary, sos::binary>>)

      # >512 header segments before SOS
      many_coms = :binary.copy(<<0xFF, 0xFE, 2::16-big>>, 513)

      assert {:error, :invalid_image} =
               ImageValidator.validate(
                 <<0xFF, 0xD8, many_coms::binary, small_sof::binary, sos::binary>>
               )

      # SOS with zero scan data bytes
      empty_sos = <<0xFF, 0xDA, 8::16-big, 1, 1, 0, 0, 63, 0>>

      assert {:error, :invalid_image} =
               ImageValidator.validate(<<0xFF, 0xD8, small_sof::binary, empty_sos::binary>>)

      refute_received :nif_decode_started
    end
  end

  describe "animation frame and cumulative pixel caps" do
    defp build_gif(frames) do
      header = <<"GIF89a", 4::16-little, 4::16-little, 0x00, 0, 0>>

      blocks =
        for {w, h} <- frames, into: <<>> do
          <<0x2C, 0::16-little, 0::16-little, w::16-little, h::16-little, 0, 2, 1, 0, 0>>
        end

      header <> blocks <> <<0x3B>>
    end

    defp build_apng(num_frames, fctl_dims) do
      sig = <<137, 80, 78, 71, 13, 10, 26, 10>>

      png_chunk = fn type, data ->
        crc = :erlang.crc32([type, data])
        <<byte_size(data)::32-big, type::4-binary, data::binary, crc::32-big>>
      end

      ihdr = png_chunk.("IHDR", <<4::32-big, 4::32-big, 8, 2, 0, 0, 0>>)
      actl = png_chunk.("acTL", <<num_frames::32-big, 0::32-big>>)

      fctls =
        fctl_dims
        |> Enum.with_index()
        |> Enum.map(fn {{w, h}, idx} ->
          png_chunk.(
            "fcTL",
            <<idx::32-big, w::32-big, h::32-big, 0::32-big, 0::32-big, 1::16-big, 10::16-big, 0,
              0>>
          )
        end)

      IO.iodata_to_binary([sig, ihdr, actl, fctls, png_chunk.("IEND", <<>>)])
    end

    defp build_animated_webp(frame_dims) do
      riff_chunk = fn fourcc, payload ->
        pad = if rem(byte_size(payload), 2) == 1, do: <<0>>, else: <<>>
        <<fourcc::4-binary, byte_size(payload)::32-little, payload::binary, pad::binary>>
      end

      vp8x = riff_chunk.("VP8X", <<0x02, 0::24-little, 3::24-little, 3::24-little>>)

      anmfs =
        Enum.map(frame_dims, fn {w, h} ->
          riff_chunk.(
            "ANMF",
            <<0::24-little, 0::24-little, w - 1::24-little, h - 1::24-little, 10::24-little, 0>>
          )
        end)

      body = IO.iodata_to_binary([vp8x | anmfs])
      <<"RIFF", 4 + byte_size(body)::32-little, "WEBP", body::binary>>
    end

    test "enforces max_frames and max_total_pixels across GIF, WebP, and APNG before NIF decode" do
      handler_id = {:frame_cap_spy, make_ref()}
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:ex_ratatui, :image, :decode, :start],
          fn _ev, _meas, _meta, pid -> send(pid, :nif_decode_started) end,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # GIF: 0 frames, >max_frames, and cumulative pixel cap
      assert {:error, :invalid_image} = ImageValidator.validate(build_gif([]))

      assert {:error, :too_many_frames} =
               ImageValidator.validate(build_gif(List.duplicate({4, 4}, 301)))

      assert {:error, :too_many_frames} =
               ImageValidator.validate(build_gif(List.duplicate({4, 4}, 4)), max_frames: 3)

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(build_gif(List.duplicate({10, 10}, 5)),
                 max_total_pixels: 400
               )

      # WebP: >max_frames and cumulative pixel cap
      assert {:error, :too_many_frames} =
               ImageValidator.validate(build_animated_webp(List.duplicate({4, 4}, 301)))

      assert {:error, :too_many_frames} =
               ImageValidator.validate(build_animated_webp(List.duplicate({4, 4}, 4)),
                 max_frames: 3
               )

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(build_animated_webp(List.duplicate({10, 10}, 5)),
                 max_total_pixels: 400
               )

      # APNG: 0 acTL frames, >max_frames via acTL, >max_frames via fcTL, cumulative pixel cap
      assert {:error, :invalid_image} = ImageValidator.validate(build_apng(0, []))

      assert {:error, :too_many_frames} = ImageValidator.validate(build_apng(301, []))

      assert {:error, :too_many_frames} =
               ImageValidator.validate(build_apng(2, List.duplicate({4, 4}, 3)), max_frames: 2)

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(build_apng(5, List.duplicate({10, 10}, 5)),
                 max_total_pixels: 400
               )

      # Invalid options rejected before NIF decode
      png = decode_b64(@png_3x2_b64)
      assert {:error, :invalid_image} = ImageValidator.validate(png, max_frames: 0)
      assert {:error, :invalid_image} = ImageValidator.validate(png, max_frames: :bad)
      assert {:error, :invalid_image} = ImageValidator.validate(png, max_total_pixels: 0)
      assert {:error, :invalid_image} = ImageValidator.validate(png, max_total_pixels: -1)

      refute_received :nif_decode_started
    end
  end

  describe "ImageSanitizer & validate_and_sanitize/2" do
    defp build_tiff_exif(orientation, extra_ascii \\ "Canon GPS_SECRET_40.7128N") do
      extra = extra_ascii <> <<0>>
      # Two IFD0 entries: Orientation (0x0112) + ImageDescription (0x010E)
      extra_offset = 8 + 2 + 24 + 4

      <<"MM", 42::16-big, 8::32-big, 2::16-big, 0x010E::16-big, 2::16-big,
        byte_size(extra)::32-big, extra_offset::32-big, 0x0112::16-big, 3::16-big, 1::32-big,
        orientation::16-big, 0::16-big, 0::32-big, extra::binary>>
    end

    defp png_chunk(type, data) do
      crc = :erlang.crc32([type, data])
      <<byte_size(data)::32-big, type::4-binary, data::binary, crc::32-big>>
    end

    defp jpeg_segment(marker, payload) do
      <<0xFF, marker, byte_size(payload) + 2::16-big, payload::binary>>
    end

    test "strips JPEG EXIF/GPS/XMP/IPTC/COM/thumbnail/trailing bytes and optionally preserves Orientation" do
      <<0xFF, 0xD8, rest::binary>> = decode_b64(@jpeg_sof0_3x2_b64)
      exif_o6 = <<"Exif", 0, 0, build_tiff_exif(6)::binary>>
      exif_o1 = <<"Exif", 0, 0, build_tiff_exif(1)::binary>>
      xmp = <<"http://ns.adobe.com/xap/1.0/\0<x:xmpmeta>SECRET_XMP</x:xmpmeta>">>
      iptc = <<"Photoshop 3.0\0SECRET_IPTC">>
      icc = <<"ICC_PROFILE\0", 1, 1, "ICCDATA">>
      adobe = <<"Adobe", 100::16-big, 0::16-big, 0::16-big, 0>>

      dirty_o6 =
        <<0xFF, 0xD8, jpeg_segment(0xE1, exif_o6)::binary, jpeg_segment(0xE1, xmp)::binary,
          jpeg_segment(0xED, iptc)::binary, jpeg_segment(0xFE, "SECRET_COMMENT")::binary,
          jpeg_segment(0xE2, icc)::binary, jpeg_segment(0xEE, adobe)::binary, rest::binary,
          "TRAILING_POLYGLOT">>

      assert {:ok, clean_o6, meta} = ImageValidator.validate_and_sanitize(dirty_o6)
      assert meta.content_type == "image/jpeg"
      assert meta.byte_size == byte_size(clean_o6)
      assert meta.sha256 == expected_sha256(clean_o6)

      refute clean_o6 =~ "Canon"
      refute clean_o6 =~ "GPS_SECRET"
      refute clean_o6 =~ "SECRET_XMP"
      refute clean_o6 =~ "SECRET_IPTC"
      refute clean_o6 =~ "SECRET_COMMENT"
      refute clean_o6 =~ "TRAILING_POLYGLOT"
      assert clean_o6 =~ "ICC_PROFILE\0"
      assert clean_o6 =~ "Adobe"
      assert clean_o6 =~ <<0xFF, 0xE1, 34::16-big, "Exif", 0, 0>>
      assert ImageSanitizer.extract_exif_orientation(binary_part(clean_o6, 6, 32)) == 6
      assert {:ok, _} = ExRatatui.Image.new(clean_o6)

      # Orientation=1 and preserve_orientation: false both drop APP1 entirely
      dirty_o1 =
        <<0xFF, 0xD8, jpeg_segment(0xE1, exif_o1)::binary, rest::binary>>

      assert {:ok, clean_o1, _} = ImageValidator.validate_and_sanitize(dirty_o1)
      refute clean_o1 =~ "Exif"
      assert {:ok, _} = ExRatatui.Image.new(clean_o1)

      assert {:ok, stripped_all, _} =
               ImageValidator.validate_and_sanitize(dirty_o6, preserve_orientation: false)

      refute stripped_all =~ "Exif"
      assert {:ok, _} = ExRatatui.Image.new(stripped_all)

      # Clean JPEG is byte-for-byte identical
      clean_orig = decode_b64(@jpeg_sof0_3x2_b64)
      assert {:ok, ^clean_orig} = ImageSanitizer.strip_metadata("image/jpeg", clean_orig)
    end

    test "strips PNG eXIf/tEXt/zTXt/iTXt/tIME/private chunks and trailing bytes" do
      sig = <<137, 80, 78, 71, 13, 10, 26, 10>>
      clean_png = decode_b64(@png_3x2_b64)

      <<^sig::binary, ihdr_len::32-big, "IHDR", ihdr_body::binary-size(ihdr_len),
        ihdr_crc::32-big, rest::binary>> = clean_png

      ihdr = <<ihdr_len::32-big, "IHDR", ihdr_body::binary, ihdr_crc::32-big>>

      dirty_png =
        IO.iodata_to_binary([
          sig,
          ihdr,
          png_chunk("eXIf", build_tiff_exif(6)),
          png_chunk("tEXt", <<"Comment", 0, "SecretPrompt">>),
          png_chunk("zTXt", <<"Desc", 0, 0, "ZIP">>),
          png_chunk("iTXt", <<"XML:com.adobe.xmp", 0, 0, 0, 0, 0, "XMP_SECRET">>),
          png_chunk("tIME", <<2026::16-big, 12, 21, 17, 0, 0>>),
          png_chunk("prIv", "PRIVATE_SECRET"),
          png_chunk("sRGB", <<0>>),
          rest,
          "TRAILING_BYTES"
        ])

      assert {:ok, sanitized, meta} = ImageValidator.validate_and_sanitize(dirty_png)
      assert meta.content_type == "image/png"
      assert meta.byte_size == byte_size(sanitized)
      assert meta.sha256 == expected_sha256(sanitized)

      refute sanitized =~ "GPS_SECRET"
      refute sanitized =~ "SecretPrompt"
      refute sanitized =~ "XMP_SECRET"
      refute sanitized =~ "PRIVATE_SECRET"
      refute sanitized =~ "TRAILING_BYTES"
      assert sanitized =~ "sRGB"
      assert sanitized =~ "eXIf"
      assert {:ok, _} = ExRatatui.Image.new(sanitized)

      assert {:ok, no_exif, _} =
               ImageValidator.validate_and_sanitize(dirty_png, preserve_orientation: false)

      refute no_exif =~ "eXIf"
      assert {:ok, _} = ExRatatui.Image.new(no_exif)

      # Clean PNG is byte-for-byte identical
      assert {:ok, ^clean_png} = ImageSanitizer.strip_metadata("image/png", clean_png)
    end

    test "strips GIF comments, XMP app extension, and trailing bytes while keeping NETSCAPE2.0 and GCE" do
      clean_gif = decode_b64(@gif89a_9x4_b64)
      prefix_len = byte_size(clean_gif) - 1
      <<prefix::binary-size(^prefix_len), 0x3B>> = clean_gif

      comment_ext = <<0x21, 0xFE, 14, "SECRET_COMMENT", 0>>
      xmp_ext = <<0x21, 0xFF, 11, "XMP DataXMP", 10, "SECRET_XMP", 0>>
      netscape_ext = <<0x21, 0xFF, 11, "NETSCAPE2.0", 3, 1, 0, 0, 0>>

      dirty_gif = prefix <> comment_ext <> xmp_ext <> netscape_ext <> <<0x3B>> <> "TRAILING"

      assert {:ok, sanitized, meta} = ImageValidator.validate_and_sanitize(dirty_gif)
      assert meta.content_type == "image/gif"
      assert meta.byte_size == byte_size(sanitized)
      refute sanitized =~ "SECRET_COMMENT"
      refute sanitized =~ "SECRET_XMP"
      refute sanitized =~ "TRAILING"
      assert sanitized =~ "NETSCAPE2.0"
      assert {:ok, _} = ExRatatui.Image.new(sanitized)

      # Clean GIF is byte-for-byte identical
      assert {:ok, ^clean_gif} = ImageSanitizer.strip_metadata("image/gif", clean_gif)
    end

    test "strips WebP EXIF/XMP/JUNK, updates VP8X flags, and unwraps empty VP8X" do
      riff_chunk = fn fourcc, payload ->
        pad = if rem(byte_size(payload), 2) == 1, do: <<0>>, else: <<>>
        <<fourcc::4-binary, byte_size(payload)::32-little, payload::binary, pad::binary>>
      end

      <<"RIFF", _::32-little, "WEBP", vp8l_chunk::binary>> = decode_b64(@webp_vp8l_300x500_b64)

      vp8x_with_exif_xmp =
        riff_chunk.("VP8X", <<0x0C, 0::24-little, 299::24-little, 499::24-little>>)

      exif_chunk = riff_chunk.("EXIF", build_tiff_exif(6))
      xmp_chunk = riff_chunk.("XMP ", "SECRET_XMP_DATA")
      junk_chunk = riff_chunk.("JUNK", "SECRET_JUNK")

      body =
        IO.iodata_to_binary([vp8x_with_exif_xmp, vp8l_chunk, exif_chunk, xmp_chunk, junk_chunk])

      dirty_webp = <<"RIFF", 4 + byte_size(body)::32-little, "WEBP", body::binary>>

      # With preserve_orientation: true -> keeps minimal 26-byte EXIF and VP8X EXIF flag only
      assert {:ok, clean_o6, meta} = ImageValidator.validate_and_sanitize(dirty_webp)
      assert meta.content_type == "image/webp"
      refute clean_o6 =~ "Canon"
      refute clean_o6 =~ "GPS_SECRET"
      refute clean_o6 =~ "SECRET_XMP_DATA"
      refute clean_o6 =~ "SECRET_JUNK"
      assert clean_o6 =~ "EXIF"
      assert <<"RIFF", _::32-little, "WEBP", "VP8X", 10::32-little, 0x08, _::binary>> = clean_o6
      assert {:ok, _} = ExRatatui.Image.new(clean_o6)

      # With preserve_orientation: false -> drops EXIF and unwraps VP8X to simple VP8L
      assert {:ok, unwrapped, _} =
               ImageValidator.validate_and_sanitize(dirty_webp, preserve_orientation: false)

      refute unwrapped =~ "EXIF"
      refute unwrapped =~ "VP8X"
      assert <<"RIFF", _::32-little, "WEBP", "VP8L", _::binary>> = unwrapped
      assert {:ok, _} = ExRatatui.Image.new(unwrapped)

      # Existing fixture with EXIF metadata also sanitizes & decodes cleanly
      existing_vp8x_exif = decode_b64(@webp_vp8x_exif_300x200_b64)

      assert {:ok, sanitized_fixture, _} =
               ImageValidator.validate_and_sanitize(existing_vp8x_exif)

      assert {:ok, _} = ExRatatui.Image.new(sanitized_fixture)
    end

    test "enforces JPEG post-SOS marker limit, collapses 0xFF fill bytes, orders APP0 before APP1, and strips malformed APP2/APP14" do
      <<0xFF, 0xD8, app0::binary-size(18), rest::binary>> = decode_b64(@jpeg_sof0_3x2_b64)
      assert <<0xFF, 0xE0, 16::16-big, "JFIF", 0, _::binary>> = app0

      # 1. APP0 precedes synthesized APP1 Exif
      exif_o6 = <<"Exif", 0, 0, build_tiff_exif(6)::binary>>

      ordered_dirty =
        <<0xFF, 0xD8, app0::binary, jpeg_segment(0xE1, exif_o6)::binary, rest::binary>>

      assert {:ok, ordered_clean, _} = ImageValidator.validate_and_sanitize(ordered_dirty)

      assert <<0xFF, 0xD8, ^app0::binary-size(18), 0xFF, 0xE1, 34::16-big, "Exif", 0, 0,
               _::binary>> = ordered_clean

      # 2. Consecutive 0xFF fill bytes before a marker collapse cleanly
      filled =
        <<0xFF, 0xD8, 0xFF, 0xFF, 0xFF, 0xE0, binary_part(app0, 2, 16)::binary, rest::binary>>

      assert {:ok, collapsed, _} = ImageValidator.validate_and_sanitize(filled)
      assert <<0xFF, 0xD8, ^app0::binary-size(18), _::binary>> = collapsed
      assert {:ok, _} = ExRatatui.Image.new(collapsed)

      # 3. Oversized APP14 Adobe and invalid APP2 ICC_PROFILE are stripped
      bad_icc = <<"ICC_PROFILE\0", 0, 0, "BAD">>
      bad_adobe = <<"Adobe", 0::16-big, 0::16-big, 0::16-big, 0, "EXTRA">>

      bad_apps =
        <<0xFF, 0xD8, jpeg_segment(0xE2, bad_icc)::binary, jpeg_segment(0xEE, bad_adobe)::binary,
          app0::binary, rest::binary>>

      assert {:ok, stripped_apps, _} = ImageValidator.validate_and_sanitize(bad_apps)
      refute stripped_apps =~ "ICC_PROFILE"
      refute stripped_apps =~ "Adobe"

      # 4. Post-SOS marker flood (>4096 markers) returns {:error, :invalid_image}
      eoi_pos = byte_size(rest) - 2
      before_eoi = binary_part(rest, 0, eoi_pos)
      flood = :binary.copy(<<0xFF, 0xFE, 0x00, 0x02>>, 4100)
      flooded_jpeg = <<0xFF, 0xD8, app0::binary, before_eoi::binary, flood::binary, 0xFF, 0xD9>>

      assert {:error, :invalid_image} = ImageSanitizer.strip_metadata("image/jpeg", flooded_jpeg)
    end

    test "strips malformed GIF GCE and extra trailing NETSCAPE2.0 subblocks" do
      clean_gif = decode_b64(@gif89a_9x4_b64)
      prefix_len = byte_size(clean_gif) - 1
      <<prefix::binary-size(^prefix_len), 0x3B>> = clean_gif

      bad_gce = <<0x21, 0xF9, 5, 0, 0, 0, 0, 99, 0>>
      smuggled_loop = <<0x21, 0xFF, 11, "NETSCAPE2.0", 3, 1, 2, 0, 8, "SMUGGLED", 0>>
      dirty_gif = prefix <> bad_gce <> smuggled_loop <> <<0x3B>>

      assert {:ok, sanitized} = ImageSanitizer.strip_metadata("image/gif", dirty_gif)
      refute sanitized =~ "SMUGGLED"
      refute sanitized =~ <<0x21, 0xF9, 5>>
      assert sanitized =~ <<0x21, 0xFF, 11, "NETSCAPE2.0", 3, 1, 2, 0, 0>>
    end

    test "rejects and strips embedded metadata subchunks inside WebP ANMF" do
      riff_chunk = fn fourcc, payload ->
        pad = if rem(byte_size(payload), 2) == 1, do: <<0>>, else: <<>>
        <<fourcc::4-binary, byte_size(payload)::32-little, payload::binary, pad::binary>>
      end

      <<"RIFF", _::32-little, "WEBP", vp8l_chunk::binary>> = decode_b64(@webp_vp8l_300x500_b64)
      vp8x = riff_chunk.("VP8X", <<0x02, 0::24-little, 299::24-little, 499::24-little>>)
      anim = riff_chunk.("ANIM", <<0::32-little, 0::16-little>>)

      frame_hdr =
        <<0::24-little, 0::24-little, 299::24-little, 499::24-little, 100::24-little, 0>>

      clean_anmf = riff_chunk.("ANMF", frame_hdr <> vp8l_chunk)
      clean_body = IO.iodata_to_binary([vp8x, anim, clean_anmf])
      clean_webp = <<"RIFF", 4 + byte_size(clean_body)::32-little, "WEBP", clean_body::binary>>
      assert {:ok, _} = ImageValidator.validate(clean_webp)
      assert {:ok, ^clean_webp} = ImageSanitizer.strip_metadata("image/webp", clean_webp)

      exif_sub = riff_chunk.("EXIF", build_tiff_exif(6))
      xmp_sub = riff_chunk.("XMP ", "ANMF_SECRET_XMP")
      dirty_anmf = riff_chunk.("ANMF", frame_hdr <> vp8l_chunk <> exif_sub <> xmp_sub)
      dirty_body = IO.iodata_to_binary([vp8x, anim, dirty_anmf])
      dirty_webp = <<"RIFF", 4 + byte_size(dirty_body)::32-little, "WEBP", dirty_body::binary>>

      assert {:error, :invalid_image} = ImageValidator.validate(dirty_webp)
      assert {:ok, stripped} = ImageSanitizer.strip_metadata("image/webp", dirty_webp)
      refute stripped =~ "ANMF_SECRET_XMP"
      refute stripped =~ "GPS_SECRET"
      assert stripped == clean_webp
    end
  end
end
