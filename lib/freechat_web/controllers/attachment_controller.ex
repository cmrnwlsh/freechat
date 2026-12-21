defmodule FreechatWeb.AttachmentController do
  @moduledoc """
  Serves authenticated, room-authorized chat image attachments with strict
  sandboxing headers, safe Content-Disposition, and conditional ETag caching.
  """

  use FreechatWeb, :controller

  alias Freechat.Chat
  alias Freechat.Chat.MessageAttachment

  @cache_control "private, no-cache"
  @media_csp "default-src 'none'; frame-ancestors 'none'; sandbox"

  @doc """
  Serves an attachment binary for members of the attachment's room, returning
  `304 Not Modified` on matching `If-None-Match` or `404 Not Found` for unknown
  and unauthorized attachment IDs alike.
  """
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    if get_req_header(conn, "if-none-match") == [] do
      serve_attachment_with_blob(conn, scope, id)
    else
      serve_conditional_attachment(conn, scope, id)
    end
  end

  defp serve_conditional_attachment(conn, scope, id) do
    case Chat.get_attachment_metadata(scope, id) do
      {:ok, attachment} ->
        if etag_matches?(conn, attachment.sha256) do
          conn
          |> put_media_cache_and_security_headers(~s("#{attachment.sha256}"))
          |> send_resp(:not_modified, "")
        else
          serve_attachment_with_blob(conn, scope, id)
        end

      {:error, _reason} ->
        send_not_found(conn)
    end
  end

  defp serve_attachment_with_blob(conn, scope, id) do
    case Chat.get_attachment_with_blob(scope, id) do
      {:ok, attachment, blob} ->
        send_attachment(conn, attachment, blob)

      {:error, _reason} ->
        send_not_found(conn)
    end
  end

  defp send_not_found(conn) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(:not_found, "Not found")
  end

  defp send_attachment(conn, attachment, blob) do
    etag = ~s("#{attachment.sha256}")
    conn = put_media_cache_and_security_headers(conn, etag)

    if etag_matches?(conn, attachment.sha256) do
      send_resp(conn, :not_modified, "")
    else
      safe_type = safe_content_type(attachment.content_type)

      conn
      |> put_resp_content_type(safe_type, nil)
      |> put_resp_header("content-disposition", content_disposition(attachment, safe_type))
      |> send_resp(:ok, blob)
    end
  end

  defp put_media_cache_and_security_headers(conn, etag) do
    conn
    |> put_resp_header("etag", etag)
    |> put_resp_header("cache-control", @cache_control)
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", @media_csp)
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
  end

  defp safe_content_type(content_type) do
    if content_type in MessageAttachment.allowed_content_types() do
      content_type
    else
      "application/octet-stream"
    end
  end

  defp content_disposition(
         %MessageAttachment{filename: filename, content_type: content_type},
         safe_type
       ) do
    clean = MessageAttachment.sanitize_filename(filename, content_type)
    disposition = if safe_type == "application/octet-stream", do: "attachment", else: "inline"

    if safe_ascii_filename?(clean) do
      ~s(#{disposition}; filename="#{clean}")
    else
      ascii_fallback = ascii_fallback_filename(clean, content_type)
      encoded = URI.encode(clean, &rfc5987_attr_char?/1)
      ~s(#{disposition}; filename="#{ascii_fallback}"; filename*=UTF-8''#{encoded})
    end
  end

  defp safe_ascii_filename?(<<>>), do: true

  defp safe_ascii_filename?(<<byte, rest::binary>>)
       when byte in 0x20..0x7E and byte not in [?", ?\\, ?;],
       do: safe_ascii_filename?(rest)

  defp safe_ascii_filename?(_), do: false

  defp ascii_fallback_filename(clean, content_type) do
    decomposed =
      case :unicode.characters_to_nfd_binary(clean) do
        bin when is_binary(bin) -> bin
        _ -> clean
      end

    decomposed
    |> strip_to_safe_ascii()
    |> MessageAttachment.sanitize_filename(content_type)
  end

  defp strip_to_safe_ascii(bin) do
    for <<byte <- bin>>, byte in 0x20..0x7E and byte not in [?", ?\\, ?;], into: <<>> do
      <<byte>>
    end
  end

  defp rfc5987_attr_char?(byte) do
    byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in ~c"!#$&+-.^_`|~"
  end

  defp etag_matches?(conn, sha256) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.any?(&if_none_match_header_matches?(&1, sha256))
  end

  defp if_none_match_header_matches?(header, sha256) when is_binary(header) do
    case skip_ows(header) do
      <<"*", rest::binary>> -> skip_ows(rest) == <<>>
      rest -> parse_etag_list(rest, sha256)
    end
  end

  defp parse_etag_list(rest, sha256) do
    case skip_ows_and_commas(rest) do
      <<>> -> false
      non_empty -> parse_next_etag(non_empty, sha256)
    end
  end

  defp parse_next_etag(<<"W/", ?", rest::binary>>, sha256), do: consume_quoted_etag(rest, sha256)
  defp parse_next_etag(<<?", rest::binary>>, sha256), do: consume_quoted_etag(rest, sha256)
  defp parse_next_etag(_invalid, _sha256), do: false

  defp consume_quoted_etag(bin, sha256) do
    case :binary.match(bin, <<?">>) do
      {len, 1} ->
        candidate = binary_part(bin, 0, len)
        after_quote = binary_part(bin, len + 1, byte_size(bin) - len - 1)
        check_parsed_etag(candidate, after_quote, sha256)

      :nomatch ->
        false
    end
  end

  defp check_parsed_etag(candidate, after_quote, sha256) do
    case skip_ows(after_quote) do
      <<>> ->
        candidate == sha256

      <<",", rest::binary>> ->
        candidate == sha256 or parse_etag_list(rest, sha256)

      _invalid ->
        false
    end
  end

  defp skip_ows(<<c, rest::binary>>) when c in [?\s, ?\t], do: skip_ows(rest)
  defp skip_ows(rest), do: rest

  defp skip_ows_and_commas(<<c, rest::binary>>) when c in [?\s, ?\t, ?,],
    do: skip_ows_and_commas(rest)

  defp skip_ows_and_commas(rest), do: rest
end
