defmodule Freechat.Chat.MessageAttachment do
  @moduledoc """
  Metadata schema for an image attachment linked to a chat message. Raw image
  bytes live in `Freechat.Chat.AttachmentBlob` so timeline queries stay light.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Freechat.Accounts.User
  alias Freechat.Chat.{AttachmentBlob, Message, Room}
  alias Freechat.UUID

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @allowed_content_types ["image/png", "image/jpeg", "image/gif", "image/webp"]
  @allowed_extensions ~w(.png .jpg .jpeg .gif .webp)
  @max_filename_length 120
  @max_extension_length 16
  @sha256_regex ~r/\A[0-9a-f]{64}\z/

  # C0, DEL, C1, ZWSP, Unicode line/paragraph separators, and BOM
  @control_chars_regex ~r/[\x00-\x1F\x7F\x{0080}-\x{009F}\x{200B}\x{2028}-\x{2029}\x{FEFF}]/u
  # Soft hyphen, word joiner, Hangul filler, and Unicode Tag characters
  @invisible_format_regex ~r/[\x{00AD}\x{2060}\x{3164}\x{E0000}-\x{E007F}]/u
  # Bidi controls/overrides/isolates, path separators, quotes, semicolons, and angle brackets
  @bidi_and_syntax_regex ~r/[\x{061C}\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}\/\\"'`;<>]/u
  @invisible_stem_regex ~r/\A[\x{200C}\x{200D}\x{FE0E}\x{FE0F}\s.]+\z/u
  @whitespace_run_regex ~r/\s+/u
  @leading_dots_and_space_regex ~r/^[\s.]+/u
  @trailing_dots_and_space_regex ~r/[\s.]+$/u

  @type t :: %__MODULE__{
          id: binary() | nil,
          message_id: binary() | nil,
          room_id: binary() | nil,
          user_id: binary() | nil,
          filename: String.t() | nil,
          content_type: String.t() | nil,
          byte_size: pos_integer() | nil,
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          sha256: String.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "message_attachments" do
    field :filename, :string
    field :content_type, :string
    field :byte_size, :integer
    field :width, :integer
    field :height, :integer
    field :sha256, :string

    belongs_to :message, Message
    belongs_to :room, Room
    belongs_to :user, User
    has_one :blob, AttachmentBlob, foreign_key: :attachment_id

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  Returns the allowlist of supported image MIME content types.
  """
  @spec allowed_content_types() :: [String.t()]
  def allowed_content_types, do: @allowed_content_types

  @doc """
  Builds a changeset validating verified image metadata and sanitizing `filename`.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(attachment, attrs) do
    attachment
    |> cast(attrs, [
      :message_id,
      :room_id,
      :user_id,
      :filename,
      :content_type,
      :byte_size,
      :width,
      :height,
      :sha256
    ])
    |> put_sanitized_filename()
    |> validate_required([
      :message_id,
      :room_id,
      :user_id,
      :filename,
      :content_type,
      :byte_size,
      :width,
      :height,
      :sha256
    ])
    |> validate_uuid(:message_id)
    |> validate_uuid(:room_id)
    |> validate_uuid(:user_id)
    |> validate_length(:filename, min: 1, max: @max_filename_length)
    |> validate_inclusion(:content_type, @allowed_content_types)
    |> validate_number(:byte_size, greater_than: 0)
    |> validate_number(:width, greater_than: 0)
    |> validate_number(:height, greater_than: 0)
    |> validate_format(:sha256, @sha256_regex,
      message: "must be a 64-character lowercase hex digest"
    )
    |> foreign_key_constraint(:message_id)
    |> foreign_key_constraint(:room_id)
    |> foreign_key_constraint(:user_id)
  end

  @doc """
  Sanitizes an untrusted upload filename into a safe basename of at most 120
  Unicode codepoints, falling back to a MIME-appropriate default when blank or
  invalid (including invalid UTF-8).
  """
  @spec sanitize_filename(term(), String.t() | nil) :: String.t()
  def sanitize_filename(raw_filename, content_type \\ nil)

  def sanitize_filename(raw_filename, content_type) when is_binary(raw_filename) do
    if String.valid?(raw_filename) do
      raw_filename
      |> extract_basename()
      |> strip_unsafe_chars()
      |> strip_edge_dots_and_space()
      |> cap_filename_length()
      |> reject_invisible_stem()
      |> fallback_if_blank(content_type)
    else
      fallback_filename(content_type)
    end
  end

  def sanitize_filename(_raw_filename, content_type), do: fallback_filename(content_type)

  defp put_sanitized_filename(changeset) do
    if Keyword.has_key?(changeset.errors, :filename) do
      changeset
    else
      raw = get_field(changeset, :filename)
      content_type = get_field(changeset, :content_type)
      put_change(changeset, :filename, sanitize_filename(raw, content_type))
    end
  end

  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [{field, "is invalid"}]
      end
    end)
  end

  defp extract_basename(raw) do
    raw
    |> String.replace("\\", "/")
    |> Path.basename()
  end

  defp strip_unsafe_chars(name) do
    name
    |> String.replace(@control_chars_regex, "")
    |> String.replace(@invisible_format_regex, "")
    |> String.replace(@bidi_and_syntax_regex, "")
    |> String.replace(@whitespace_run_regex, " ")
    |> String.trim()
  end

  defp strip_edge_dots_and_space(name) do
    trimmed = String.replace(name, @trailing_dots_and_space_regex, "")

    if String.starts_with?(trimmed, ".") do
      strip_leading_dot_filename(trimmed)
    else
      trimmed
    end
  end

  defp strip_leading_dot_filename(trimmed) do
    rest = String.replace(trimmed, @leading_dots_and_space_regex, "")

    if rest == "" or String.downcase("." <> rest) in @allowed_extensions do
      ""
    else
      rest
    end
  end

  defp cap_filename_length(""), do: ""

  defp cap_filename_length(name) do
    if codepoint_length(name, 0) <= @max_filename_length do
      name
    else
      truncate_preserving_extension(name)
    end
  end

  defp truncate_preserving_extension(name) do
    ext = Path.extname(name)
    ext_len = codepoint_length(ext, 0)

    if ext_len > 0 and ext_len <= @max_extension_length do
      stem =
        name
        |> Path.rootname()
        |> take_up_to_codepoints(@max_filename_length - ext_len)
        |> String.replace(@trailing_dots_and_space_regex, "")

      if stem == "", do: "", else: stem <> ext
    else
      name
      |> take_up_to_codepoints(@max_filename_length)
      |> String.replace(@trailing_dots_and_space_regex, "")
    end
  end

  defp reject_invisible_stem(""), do: ""

  defp reject_invisible_stem(name) do
    stem = Path.rootname(name)

    if Regex.match?(@invisible_stem_regex, stem) or Regex.match?(@invisible_stem_regex, name) do
      ""
    else
      name
    end
  end

  defp fallback_if_blank("", content_type), do: fallback_filename(content_type)
  defp fallback_if_blank(name, _content_type), do: name

  defp fallback_filename("image/png"), do: "image.png"
  defp fallback_filename("image/jpeg"), do: "image.jpg"
  defp fallback_filename("image/gif"), do: "image.gif"
  defp fallback_filename("image/webp"), do: "image.webp"
  defp fallback_filename(_), do: "image"

  defp codepoint_length(<<_::utf8, rest::binary>>, acc), do: codepoint_length(rest, acc + 1)
  defp codepoint_length(<<>>, acc), do: acc

  defp take_up_to_codepoints(str, max_cp), do: do_take_codepoints(str, max_cp, [])

  defp do_take_codepoints(_str, remaining, acc) when remaining <= 0 do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp do_take_codepoints(str, remaining, acc) do
    case String.next_grapheme(str) do
      {grapheme, rest} ->
        cp_len = codepoint_length(grapheme, 0)

        if cp_len <= remaining do
          do_take_codepoints(rest, remaining - cp_len, [grapheme | acc])
        else
          acc |> Enum.reverse() |> IO.iodata_to_binary()
        end

      nil ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end
end
