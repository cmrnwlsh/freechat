defmodule Freechat.E2E.WebHelpers do
  @moduledoc """
  Opaque-box Phoenix ConnTest / LiveViewTest helpers for Freechat Web E2E tests.

  Declares `@endpoint FreechatWeb.Endpoint` so `Phoenix.LiveViewTest.file_input/4`
  can connect LiveView upload channels cleanly.
  """

  @endpoint FreechatWeb.Endpoint

  import ExUnit.Assertions
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat

  @default_password "supersecretpassword"

  @doc """
  Ensures default rooms exist, registers a user, and logs them into `conn`.
  Returns `{conn, user, scope}`.
  """
  def register_and_log_in_user(conn, attrs \\ %{}) do
    Chat.ensure_default_rooms!()
    normalized = attrs |> Map.new() |> normalize_user_attrs()
    unique = System.unique_integer([:positive, :monotonic])

    username = Map.get(normalized, "username") || "u#{unique}"
    password = Map.get(normalized, "password") || @default_password
    display_name = Map.get(normalized, "display_name", String.capitalize(username))

    reg_attrs =
      normalized
      |> Map.put("username", username)
      |> Map.put("password", password)
      |> Map.put("display_name", display_name)

    {:ok, user} = Accounts.register_user(reg_attrs)
    authed_conn = FreechatWeb.ConnCase.log_in_user(conn, user)
    {authed_conn, user, Scope.for_user(user)}
  end

  @doc "Performs a real HTTP `POST /login` form login."
  def http_login(conn, username, password \\ @default_password) do
    post(conn, "/login", %{"user" => %{"username" => username, "password" => password}})
  end

  @doc "Performs a real HTTP `DELETE /logout` request."
  def http_logout(conn) do
    delete(conn, "/logout")
  end

  @doc "Returns the `content-security-policy` response header string or `nil`."
  def extract_csp_header(%Plug.Conn{} = conn) do
    conn |> get_resp_header("content-security-policy") |> List.first()
  end

  @doc "Extracts a specific CSP directive's value string from a `%Plug.Conn{}` or raw CSP string."
  def extract_csp_directive(%Plug.Conn{} = conn, directive) do
    conn |> extract_csp_header() |> extract_csp_directive(directive)
  end

  def extract_csp_directive(nil, _directive), do: nil

  def extract_csp_directive(csp, directive) when is_binary(csp) and is_binary(directive) do
    target = String.downcase(directive)

    csp
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.find_value(fn part ->
      case String.split(part, ~r/\s+/, trim: true) do
        [name | values] ->
          if String.downcase(name) == target, do: Enum.join(values, " ")

        _ ->
          nil
      end
    end)
  end

  @doc """
  Inspects `#profile_form` in rendered HTML and returns the form parameter prefix
  (e.g. `"profile"` or `"user"`) used for `display_name` / `status` / `ssh_bell_mode`.
  """
  def detect_profile_form_prefix(html) when is_binary(html) do
    doc = Floki.parse_document!(html)
    forms = Floki.find(doc, "#profile_form")

    if forms == [] do
      flunk("Expected #profile_form to be rendered in UserSettingsLive HTML")
    end

    names =
      forms
      |> Floki.find("input[name], select[name], textarea[name]")
      |> Enum.flat_map(&Floki.attribute(&1, "name"))

    prefix =
      Enum.find_value(names, fn name ->
        case Regex.run(~r/^([a-zA-Z0-9_-]+)\[(?:display_name|status|ssh_bell_mode)\]$/, name) do
          [_, found] -> found
          _ -> nil
        end
      end)

    prefix ||
      flunk(
        "Could not detect form prefix inside #profile_form; found input names: #{inspect(names)}"
      )
  end

  @doc """
  Inspects `#message-form input[type="file"]` (or `input[type="file"][form="message-form"]`)
  in rendered HTML and returns its upload name for `Phoenix.LiveViewTest.file_input/4`.
  """
  def detect_upload_input_name(html) when is_binary(html) do
    doc = Floki.parse_document!(html)

    inputs =
      Floki.find(
        doc,
        ~s(#message-form input[type="file"], input[type="file"][form="message-form"])
      )

    case inputs do
      [input | _] ->
        case Floki.attribute(input, "name") do
          [name | _] when is_binary(name) and name != "" ->
            try do
              String.to_existing_atom(name)
            rescue
              ArgumentError -> name
            end

          other ->
            flunk(
              "Expected file input for #message-form to have name attr, got: #{inspect(other)}"
            )
        end

      [] ->
        flunk(
          "Expected #message-form input[type=\"file\"] (or input[type=\"file\"][form=\"message-form\"]) to be rendered for image uploads"
        )
    end
  end

  @doc """
  Builds a LiveView `%Upload{}` handle for `#message-form` by auto-detecting both
  the file input's container selector (`#message-form` vs external `form="message-form"`
  ancestor) and upload name (atom with automatic fallback to string upload name).
  """
  def prepare_file_upload(lv, entries) when is_list(entries) do
    html = render(lv)
    {container_selector, raw_name} = detect_upload_target!(html)

    atom_name =
      try do
        String.to_existing_atom(raw_name)
      rescue
        ArgumentError -> nil
      end

    if is_atom(atom_name) and not is_nil(atom_name) do
      try do
        file_input(lv, container_selector, atom_name, entries)
      rescue
        e in RuntimeError ->
          if String.contains?(Exception.message(e), "no uploads allowed for") do
            file_input(lv, container_selector, raw_name, entries)
          else
            reraise e, __STACKTRACE__
          end
      end
    else
      file_input(lv, container_selector, raw_name, entries)
    end
  end

  @doc """
  Uploads all `entries` through `#message-form` via LiveView `file_input/4` +
  `render_upload/2` and submits `#message-form` with `body`.
  """
  def upload_and_send_images(lv, entries, body \\ "", opts \\ []) when is_list(entries) do
    upload = prepare_file_upload(lv, entries)

    Enum.each(entries, fn entry ->
      case render_upload(upload, entry.name) do
        rendered when is_binary(rendered) ->
          :ok

        {:error, reasons} ->
          flunk(
            "Expected render_upload for #{inspect(entry.name)} to succeed, got {:error, #{inspect(reasons)}}"
          )
      end
    end)

    if Keyword.get(opts, :submit, true) do
      lv
      |> form("#message-form", message: %{body: body})
      |> render_submit()
    else
      render(lv)
    end
  end

  @doc "Returns the raw HTML string for `#messages-<message_id>` or `nil` if absent."
  def find_message_html(html, message_id) when is_binary(html) do
    doc = Floki.parse_document!(html)

    case Floki.find(doc, "#messages-#{message_id}") do
      [node | _] -> Floki.raw_html(node)
      [] -> nil
    end
  end

  @doc """
  Android touch-safety regression assertion (`ORIGINAL_REQUEST.md` 2026-12-14 follow-up).

  Parses `html` with Floki, locates `#messages-<message_id>`, and verifies:
  1. NO interactive element (`<button>`, `<a>`, `<input>`, `<select>`, `<textarea>`,
     `[phx-click]`, `[role="button"]`) is effectively `opacity: 0` while still clickable
     under any Tailwind variant prefix (`opacity-0`, `opacity-[0]`, `sm:opacity-0`,
     `md:opacity-0`, `max-sm:opacity-0`, `[@media(...)]:opacity-0`) or inline `style="opacity: 0"`,
     including CSS `pointer-events-auto` descendant bypasses inside `opacity-0` subtrees.
  2. `#messages-<message_id>` renders at least one always-discoverable interactive action
     control (`<button>`, `[phx-click]`, or `[role="button"]` — excluding plain body `<a href>`
     links) visible on mobile/touch devices (preventing vacuous passes).
  """
  def assert_no_clickable_invisible_actions!(html, message_id) when is_binary(html) do
    msg_node = find_message_node!(html, message_id)

    violations = collect_invisible_clickable_violations(msg_node, %{}, [])

    if violations != [] do
      details =
        Enum.map_join(violations, "\n  - ", fn {tag, id, prefixes, classes, sample} ->
          "node <#{tag}#{if id, do: " id=\"#{id}\"", else: ""}> is clickable while opacity-0 " <>
            "(active prefixes: #{inspect(prefixes)}, classes: #{inspect(classes)}): #{sample}"
        end)

      flunk("""
      Clickable invisible action element(s) detected inside #messages-#{message_id} (Android touch bug regression):
        - #{details}
      """)
    end

    visible_actions = collect_visible_action_controls(msg_node, false, [])

    if visible_actions == [] do
      flunk("""
      Expected #messages-#{message_id} to render at least one always-discoverable interactive action control
      (cannot pass invisibility check vacuously with zero visible action buttons).
      Message HTML:
      #{Floki.raw_html(msg_node)}
      """)
    end

    :ok
  end

  @doc """
  Asserts both `assert_no_clickable_invisible_actions!/2` AND that no mobile-in-flow
  `opacity-0` interactive action container sits inside a `flex-wrap` container (preventing
  invisible blank wrapped action rows on narrow Android viewports with long usernames
  like `scoopahdoopah`, while permitting harmless non-interactive hover timestamps and
  mobile-hidden desktop hover containers such as `hidden sm:flex`).
  """
  def assert_no_wrapped_invisible_action_row!(html, message_id) when is_binary(html) do
    assert_no_clickable_invisible_actions!(html, message_id)
    msg_node = find_message_node!(html, message_id)

    wrapped_rows = collect_wrapped_invisible_action_rows(msg_node, false, [])

    if wrapped_rows != [] do
      details =
        Enum.map_join(wrapped_rows, "\n  - ", fn {tag, id, classes} ->
          "<#{tag}#{if id, do: " id=\"#{id}\"", else: ""}> classes=#{inspect(classes)}"
        end)

      flunk("""
      In-flow `opacity-0` action container(s) found inside a `flex-wrap` row in #messages-#{message_id} (can wrap onto an invisible blank row on narrow mobile viewports):
        - #{details}
      """)
    end

    :ok
  end

  @doc """
  Ensures message actions (`#edit-msg-<id>` / `#delete-msg-<id>`) are open and
  rendered for `message_id`. If hidden behind a touch-friendly popover/menu button
  (e.g. `•••` / More / Actions), clicks that trigger button first.
  """
  def ensure_message_actions_open(lv, message_id) do
    html = render(lv)
    msg_node = find_message_node!(html, message_id)

    has_direct_action? =
      has_visible_selector?(msg_node, "#delete-msg-#{message_id}") or
        has_visible_selector?(msg_node, "#edit-msg-#{message_id}")

    if has_direct_action? do
      html
    else
      case find_action_menu_button(msg_node) do
        {:ok, btn_node} ->
          click_discovered_button!(
            lv,
            "#messages-#{message_id}",
            btn_node,
            "message action menu trigger"
          )

        :none ->
          html
      end
    end
  end

  @doc "Opens message actions if needed and clicks `#edit-msg-<message_id>`."
  def trigger_edit_button(lv, message_id) do
    _ = ensure_message_actions_open(lv, message_id)
    lv |> element("#edit-msg-#{message_id}") |> render_click()
  end

  @doc "Opens message actions if needed and clicks `#delete-msg-<message_id>`."
  def trigger_delete_button(lv, message_id) do
    _ = ensure_message_actions_open(lv, message_id)
    lv |> element("#delete-msg-#{message_id}") |> render_click()
  end

  @doc """
  Finds the active delete confirmation button for `message_id` in `html`, returning
  `{scope_selector, floki_button_node}` or `nil`.

  Scope priority:
  1. Exact `#confirm-delete-msg-<message_id>`
  2. Modal scopes (`#chat-modal`, `[role="dialog"]`, `[id*="modal"]`)
  3. Inline confirmation controls inside `#messages-<message_id>` (excluding
     mobile-hidden desktop containers, step-1 delete triggers, unrelated message
     actions, and passive `"deleted"` text such as deleted-parent reply quotes).
  """
  def find_confirm_delete_button(html, message_id) when is_binary(html) do
    html |> Floki.parse_document!() |> find_confirm_delete_in_doc(message_id)
  end

  @doc """
  Returns `true` if `html` currently renders an active delete confirmation UI
  for `message_id` (`#confirm-delete-msg-<id>` or a semantic confirm-delete button
  inside `#chat-modal`, `[role="dialog"]`, `[id*="modal"]`, or `#messages-<id>`).
  """
  def has_delete_confirmation?(html, message_id) when is_binary(html) do
    find_confirm_delete_button(html, message_id) != nil
  end

  @doc """
  Clicks the explicit delete confirmation button for `message_id`.
  Prefers `#confirm-delete-msg-<id>`, then modal scopes (`#chat-modal`,
  `[role="dialog"]`, `[id*="modal"]`), then inline confirmation controls
  inside `#messages-<id>`.
  """
  def confirm_delete_button(lv, message_id) do
    confirm_id = "#confirm-delete-msg-#{message_id}"

    if has_element?(lv, confirm_id) do
      lv |> element(confirm_id) |> render_click()
    else
      html = render(lv)
      doc = Floki.parse_document!(html)

      case find_confirm_delete_in_doc(doc, message_id) do
        {scope_sel, btn_node} ->
          click_discovered_button!(lv, scope_sel, btn_node, "delete confirmation button")

        nil ->
          flunk("""
          Expected a delete confirmation button (#confirm-delete-msg-#{message_id} or semantic confirm control inside #chat-modal / [role="dialog"] / [id*="modal"] / #messages-#{message_id}) after clicking #delete-msg-#{message_id}, but none was found.
          Message HTML:
          #{find_message_html(html, message_id) || "(message not in DOM)"}
          """)
      end
    end
  end

  @doc """
  Clicks the cancel-delete confirmation button for `message_id`.
  Prefers `#cancel-delete-msg-<id>`, then modal scopes (`#chat-modal`,
  `[role="dialog"]`, `[id*="modal"]`), then inline cancel controls
  inside `#messages-<id>`.
  """
  def cancel_delete_button(lv, message_id) do
    cancel_id = "#cancel-delete-msg-#{message_id}"

    if has_element?(lv, cancel_id) do
      lv |> element(cancel_id) |> render_click()
    else
      html = render(lv)
      doc = Floki.parse_document!(html)

      candidate =
        find_semantic_cancel_delete(doc, "#chat-modal", message_id) ||
          find_semantic_cancel_delete(doc, ~s([role="dialog"]), message_id) ||
          find_semantic_cancel_delete(doc, ~s([id*="modal"]), message_id) ||
          find_semantic_cancel_delete(doc, "#messages-#{message_id}", message_id)

      case candidate do
        {scope_sel, btn_node} ->
          click_discovered_button!(lv, scope_sel, btn_node, "cancel delete button")

        nil ->
          flunk("""
          Expected a cancel-delete button (#cancel-delete-msg-#{message_id} or semantic Cancel button inside #chat-modal / [role="dialog"] / [id*="modal"] / #messages-#{message_id}), but none was found.
          Message HTML:
          #{find_message_html(html, message_id) || "(message not in DOM)"}
          """)
      end
    end
  end

  @doc "Clicks an existing reaction pill for `emoji` inside `#messages-<message_id>`."
  def click_reaction_pill(lv, message_id, emoji) when is_binary(emoji) do
    html = render(lv)
    doc = Floki.parse_document!(html)
    msg_node = find_message_node!(html, message_id)

    case find_reaction_pill_button(msg_node, emoji) do
      {:ok, btn_node, true} ->
        pill_regex = Regex.compile!("#{Regex.escape(emoji)}\\s*\\d+", "u")
        pill_text = Floki.text(btn_node, sep: " ")
        text_filter = if Regex.match?(pill_regex, pill_text), do: pill_regex, else: nil

        click_discovered_button!(
          lv,
          "#messages-#{message_id}",
          btn_node,
          "reaction pill #{emoji}",
          doc: doc,
          text_filter: text_filter
        )

      {:ok, btn_node, false} ->
        click_discovered_button!(
          lv,
          "#messages-#{message_id}",
          btn_node,
          "reaction pill #{emoji}",
          doc: doc
        )

      :none ->
        flunk("""
        Expected reaction pill for #{inspect(emoji)} inside #messages-#{message_id}, but none was found.
        Message HTML:
        #{Floki.raw_html(msg_node)}
        """)
    end
  end

  @doc """
  Opens the reaction picker for `message_id` (if needed) and clicks `emoji`.
  """
  def open_reaction_picker_and_react(lv, message_id, emoji) when is_binary(emoji) do
    html = render(lv)
    msg_node = find_message_node!(html, message_id)

    case find_emoji_button(msg_node, emoji) do
      {:ok, btn_node} ->
        click_discovered_button!(
          lv,
          "#messages-#{message_id}",
          btn_node,
          "quick reaction #{emoji}"
        )

      :none ->
        picker_btn =
          case find_reaction_picker_button(msg_node) do
            {:ok, btn} ->
              btn

            :none ->
              opened_html = ensure_message_actions_open(lv, message_id)
              opened_node = find_message_node!(opened_html, message_id)

              case find_reaction_picker_button(opened_node) do
                {:ok, btn} ->
                  btn

                :none ->
                  flunk("""
                  Expected a reaction picker trigger button inside #messages-#{message_id}, but none was found.
                  Message HTML:
                  #{Floki.raw_html(opened_node)}
                  """)
              end
          end

        after_open =
          click_discovered_button!(
            lv,
            "#messages-#{message_id}",
            picker_btn,
            "reaction picker trigger"
          )

        doc = Floki.parse_document!(after_open)

        candidate =
          case Floki.find(doc, "#messages-#{message_id}") do
            [updated_msg | _] ->
              case find_emoji_button(updated_msg, emoji) do
                {:ok, btn} -> {"#messages-#{message_id}", btn}
                :none -> nil
              end

            [] ->
              nil
          end ||
            case find_emoji_button(doc, emoji) do
              {:ok, btn} -> {"", btn}
              :none -> nil
            end

        case candidate do
          {scope_sel, btn_node} ->
            click_discovered_button!(lv, scope_sel, btn_node, "reaction option #{emoji}")

          nil ->
            flunk(
              "Opened reaction picker on #messages-#{message_id}, but could not find button for emoji #{inspect(emoji)}"
            )
        end
    end
  end

  @doc "Opens message actions if needed and clicks the Reply button on `message_id`."
  def click_reply_button(lv, message_id) do
    html = render(lv)
    msg_node = find_message_node!(html, message_id)

    btn_node =
      case find_reply_button(msg_node, message_id) do
        {:ok, btn} ->
          btn

        :none ->
          opened_html = ensure_message_actions_open(lv, message_id)
          opened_node = find_message_node!(opened_html, message_id)

          case find_reply_button(opened_node, message_id) do
            {:ok, btn} ->
              btn

            :none ->
              flunk("""
              Expected a Reply button inside #messages-#{message_id}, but none was found.
              Message HTML:
              #{Floki.raw_html(opened_node)}
              """)
          end
      end

    click_discovered_button!(lv, "#messages-#{message_id}", btn_node, "Reply button")
  end

  @doc "Clicks the Cancel Reply button in the composer reply banner."
  def click_cancel_reply_button(lv) do
    html = render(lv)
    doc = Floki.parse_document!(html)

    btn =
      doc
      |> Floki.find("button[phx-click]")
      |> Enum.find(fn node ->
        phx_click = attr_value(node, "phx-click") || ""
        id = attr_value(node, "id") || ""
        label = node_label(node)

        Regex.match?(~r/(cancel|clear).*reply/i, phx_click) or
          Regex.match?(~r/(cancel|clear).*reply/i, id) or
          Regex.match?(~r/cancel\s+reply/i, label)
      end)

    case btn do
      nil ->
        flunk("Expected a cancel-reply button in the active reply banner, but none was found")

      btn_node ->
        click_discovered_button!(lv, "", btn_node, "cancel reply button")
    end
  end

  @doc "Clicks the inline image thumbnail / button for `attachment_id` to open the Lightbox."
  def open_image_lightbox(lv, message_id, attachment_id) do
    html = render(lv)
    msg_node = find_message_node!(html, message_id)
    target_src = "/attachments/#{attachment_id}"

    clickable =
      msg_node
      |> Floki.find("button[phx-click], a[phx-click], img[phx-click]")
      |> Enum.find(fn node ->
        has_img? = Floki.find(node, ~s(img[src="#{target_src}"])) != []
        is_target_img? = elem(node, 0) == "img" and attr_value(node, "src") == target_src

        has_att_val? =
          Enum.any?(
            ["phx-value-id", "phx-value-attachment_id", "phx-value-attachment-id"],
            fn k ->
              attr_value(node, k) == attachment_id
            end
          )

        has_img? or is_target_img? or has_att_val?
      end)

    case clickable do
      nil ->
        flunk("""
        Expected clickable image thumbnail / lightbox trigger for #{target_src} inside #messages-#{message_id}.
        Message HTML:
        #{Floki.raw_html(msg_node)}
        """)

      node ->
        click_discovered_button!(lv, "#messages-#{message_id}", node, "image lightbox trigger")
    end
  end

  @doc "Closes an open image Lightbox modal."
  def close_image_lightbox(lv) do
    html = render(lv)
    doc = Floki.parse_document!(html)
    # Exclude sidebar drawer close buttons (#close-nav-drawer-btn / #close-users-drawer-btn)
    # which always exist inside <aside> even when no lightbox is open.
    non_aside = Floki.filter_out(doc, "aside")

    candidate =
      find_scoped_lightbox_close(doc, non_aside) ||
        find_unscoped_lightbox_close(doc, non_aside)

    case candidate do
      nil ->
        flunk("Expected an open image lightbox close button, but none was found")

      {scope_sel, node, extra_selector} ->
        click_discovered_button!(
          lv,
          scope_sel,
          node,
          "lightbox close button",
          doc: doc,
          extra_selector: extra_selector
        )
    end
  end

  @doc "Fetches a key from a push_event payload map supporting both atom and string keys."
  def payload_get(payload, key) when is_map(payload) and is_atom(key) do
    case Map.fetch(payload, key) do
      {:ok, val} -> val
      :error -> Map.get(payload, Atom.to_string(key))
    end
  end

  def payload_get(payload, key) when is_map(payload) and is_binary(key) do
    case Map.fetch(payload, key) do
      {:ok, val} ->
        val

      :error ->
        case Enum.find(payload, fn {k, _v} -> is_atom(k) and Atom.to_string(k) == key end) do
          {_, val} -> val
          nil -> nil
        end
    end
  end

  # -- Private Floki / DOM helpers --

  defp detect_upload_target!(html) when is_binary(html) do
    doc = Floki.parse_document!(html)

    case Floki.find(doc, ~s(#message-form input[type="file"])) do
      [input | _] ->
        {"#message-form", extract_upload_raw_name!(input)}

      [] ->
        case Floki.find(doc, ~s(input[type="file"][form="message-form"])) do
          [input | _] ->
            {find_external_upload_container(doc), extract_upload_raw_name!(input)}

          [] ->
            flunk(
              "Expected #message-form input[type=\"file\"] (or input[type=\"file\"][form=\"message-form\"]) to be rendered for image uploads"
            )
        end
    end
  end

  defp extract_upload_raw_name!(input) do
    case Floki.attribute(input, "name") do
      [name | _] when is_binary(name) and name != "" ->
        name

      other ->
        flunk("Expected file input for #message-form to have name attr, got: #{inspect(other)}")
    end
  end

  defp find_external_upload_container(doc) do
    external_sel = ~s(input[type="file"][form="message-form"])

    preferred =
      Enum.find(["#chat-workspace", "footer", "main"], fn sel ->
        length(Floki.find(doc, sel)) == 1 and
          Floki.find(doc, "#{sel} #{external_sel}") != []
      end)

    preferred ||
      find_enclosing_id_selector(doc, external_sel) ||
      find_unique_root_tag_selector(doc, external_sel) ||
      "[data-phx-main]"
  end

  defp find_enclosing_id_selector(doc, external_sel) do
    doc
    |> Floki.find("[id]")
    |> Enum.reverse()
    |> Enum.find_value(fn {tag, _attrs, children} = node ->
      id = attr_value(node, "id")

      if tag != "input" and is_binary(id) and id != "" and
           Floki.find(children, external_sel) != [] and
           length(Floki.find(doc, "##{id}")) == 1 do
        "##{id}"
      end
    end)
  end

  defp find_unique_root_tag_selector(doc, external_sel) do
    Enum.find_value(doc, fn
      {tag, _attrs, children} when tag != "input" ->
        if Floki.find(children, external_sel) != [] and length(Floki.find(doc, tag)) == 1 do
          tag
        end

      _ ->
        nil
    end)
  end

  defp find_message_node!(html, message_id) do
    doc = Floki.parse_document!(html)

    case Floki.find(doc, "#messages-#{message_id}") do
      [node | _] ->
        node

      [] ->
        flunk(
          "Expected #messages-#{message_id} to be rendered in LiveView HTML, but it was not found"
        )
    end
  end

  defp class_tokens(node) do
    node |> attr_value("class") |> to_string() |> String.split(~r/\s+/, trim: true)
  end

  defp attr_value({_tag, attrs, _children}, name) do
    case List.keyfind(attrs, name, 0) do
      {_, val} -> val
      nil -> nil
    end
  end

  defp attr_value(_, _), do: nil

  defp normalize_user_attrs(attrs) when is_map(attrs) do
    Map.new(attrs, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} when is_binary(k) -> {k, v}
    end)
  end

  defp interactive_node?({tag, attrs, _children}) do
    tag in ["button", "a", "input", "select", "textarea"] or
      List.keymember?(attrs, "phx-click", 0) or
      List.keyfind(attrs, "role", 0) == {"role", "button"}
  end

  defp interactive_node?(_), do: false

  defp action_control_node?({tag, attrs, _children}) do
    tag == "button" or
      List.keymember?(attrs, "phx-click", 0) or
      List.keyfind(attrs, "role", 0) == {"role", "button"}
  end

  defp action_control_node?(_), do: false

  defp has_interactive_descendant?({_tag, _attrs, children}) do
    Enum.any?(children, fn
      {_t, _a, _c} = child -> interactive_node?(child) or has_interactive_descendant?(child)
      _ -> false
    end)
  end

  defp has_interactive_descendant?(_), do: false

  defp style_value(node), do: attr_value(node, "style") || ""

  defp inline_opacity_zero?(style) do
    Regex.match?(
      ~r/(?:^|;)\s*opacity\s*:\s*(?:0(?:\.0+)?|\.0+)%?(?:\s*!important)?(?:\s*;|\s*$)/i,
      style
    )
  end

  defp inline_pointer_events_none?(style) do
    Regex.match?(~r/(?:^|;)\s*pointer-events\s*:\s*none(?:\s*!important)?(?:\s*;|\s*$)/i, style)
  end

  defp inline_pointer_events_auto?(style) do
    Regex.match?(~r/(?:^|;)\s*pointer-events\s*:\s*auto(?:\s*!important)?(?:\s*;|\s*$)/i, style)
  end

  defp inline_display_none?(style) do
    Regex.match?(~r/(?:^|;)\s*display\s*:\s*none(?:\s*!important)?(?:\s*;|\s*$)/i, style)
  end

  defp inline_visibility_hidden?(style) do
    Regex.match?(~r/(?:^|;)\s*visibility\s*:\s*hidden(?:\s*!important)?(?:\s*;|\s*$)/i, style)
  end

  defp has_responsive_display_override?(tokens) do
    Enum.any?(tokens, fn token ->
      Regex.match?(
        ~r/^(?:[a-z0-9-]+:|\[[^\]]+\]:)+(?:block|inline-block|inline|flex|inline-flex|grid|inline-grid|table|table-[a-z-]+|contents|flow-root|list-item)$/,
        token
      )
    end)
  end

  defp completely_hidden_everywhere?(tokens, style) do
    inline_display_none?(style) or
      ("hidden" in tokens and not has_responsive_display_override?(tokens))
  end

  defp opacity_zero_prefixes(tokens, style) do
    token_prefixes =
      Enum.flat_map(tokens, fn token ->
        case Regex.named_captures(
               ~r/^(?<prefix>(?:[a-z0-9-]+:|\[[^\]]+\]:)*)opacity-(?:0|\[(?:0(?:\.0+)?|\.0+)%?\])$/,
               token
             ) do
          %{"prefix" => prefix} -> [prefix]
          _ -> []
        end
      end)

    inline_prefixes = if inline_opacity_zero?(style), do: [""], else: []
    Enum.uniq(token_prefixes ++ inline_prefixes)
  end

  defp disables_pointer_events_at_prefix?(tokens, style, prefix) do
    prefix != "" and
      not inline_pointer_events_auto?(style) and
      "#{prefix}pointer-events-auto" not in tokens and
      ("#{prefix}pointer-events-none" in tokens or
         "#{prefix}invisible" in tokens or
         "#{prefix}hidden" in tokens)
  end

  defp re_enables_pointer_events?(tokens, style, prefix) do
    cond do
      inline_pointer_events_auto?(style) ->
        true

      prefix != "" and "#{prefix}pointer-events-auto" in tokens ->
        true

      "pointer-events-auto" in tokens ->
        not disables_pointer_events_at_prefix?(tokens, style, prefix)

      true ->
        false
    end
  end

  defp disables_pointer_events?(tokens, style, prefix) do
    if re_enables_pointer_events?(tokens, style, prefix) do
      false
    else
      disables_pointer_events_at_prefix?(tokens, style, prefix) or
        "pointer-events-none" in tokens or
        inline_pointer_events_none?(style) or
        ("invisible" in tokens and not (prefix != "" and "#{prefix}visible" in tokens)) or
        ("sr-only" in tokens and not (prefix != "" and "#{prefix}not-sr-only" in tokens)) or
        (prefix == "" and "hidden" in tokens and not has_responsive_display_override?(tokens)) or
        inline_display_none?(style) or
        inline_visibility_hidden?(style)
    end
  end

  defp update_opacity_zero_state(inherited_state, tokens, style) do
    updated_inherited =
      Map.new(inherited_state, fn {prefix, clickable?} ->
        cond do
          re_enables_pointer_events?(tokens, style, prefix) -> {prefix, true}
          disables_pointer_events?(tokens, style, prefix) -> {prefix, false}
          true -> {prefix, clickable?}
        end
      end)

    Enum.reduce(opacity_zero_prefixes(tokens, style), updated_inherited, fn prefix, state ->
      clickable_here? = not disables_pointer_events?(tokens, style, prefix)
      Map.update(state, prefix, clickable_here?, fn prev -> prev or clickable_here? end)
    end)
  end

  defp collect_invisible_clickable_violations(
         {tag, _attrs, children} = node,
         inherited_state,
         acc
       ) do
    tokens = class_tokens(node)
    style = style_value(node)

    if completely_hidden_everywhere?(tokens, style) do
      acc
    else
      state = update_opacity_zero_state(inherited_state, tokens, style)

      active_clickable_prefixes =
        for {prefix, true} <- state, do: prefix

      acc =
        if active_clickable_prefixes != [] and interactive_node?(node) do
          sample = String.slice(Floki.raw_html(node), 0, 160)

          [
            {tag, attr_value(node, "id"), Enum.sort(active_clickable_prefixes), tokens, sample}
            | acc
          ]
        else
          acc
        end

      Enum.reduce(children, acc, fn child, inner_acc ->
        collect_invisible_clickable_violations(child, state, inner_acc)
      end)
    end
  end

  defp collect_invisible_clickable_violations(_other, _inherited_state, acc), do: acc

  defp enables_flex_wrap?(tokens, style) do
    Enum.any?(
      tokens,
      &(&1 in [
          "flex-wrap",
          "flex-wrap-reverse",
          "max-sm:flex-wrap",
          "max-md:flex-wrap",
          "max-sm:flex-wrap-reverse",
          "max-md:flex-wrap-reverse"
        ])
    ) or
      Regex.match?(~r/(?:^|;)\s*flex-wrap\s*:\s*wrap(?:-reverse)?/i, style)
  end

  defp mobile_opacity_zero?(tokens, style) do
    inline_opacity_zero?(style) or
      Enum.any?(
        tokens,
        &Regex.match?(~r/^(?:(?:max-sm|max-md):)?opacity-(?:0|\[(?:0(?:\.0+)?|\.0+)%?\])$/, &1)
      )
  end

  defp removed_from_mobile_flow?(tokens, style) do
    Enum.any?(
      tokens,
      &(&1 in ["hidden", "max-sm:hidden", "max-md:hidden", "sr-only", "absolute", "fixed"])
    ) or
      inline_display_none?(style) or
      Regex.match?(~r/(?:^|;)\s*position\s*:\s*(?:absolute|fixed)\b/i, style)
  end

  defp collect_wrapped_invisible_action_rows({tag, _attrs, children} = node, in_flex_wrap?, acc) do
    tokens = class_tokens(node)
    style = style_value(node)
    out_of_flow? = removed_from_mobile_flow?(tokens, style)

    acc =
      if in_flex_wrap? and mobile_opacity_zero?(tokens, style) and not out_of_flow? and
           (interactive_node?(node) or has_interactive_descendant?(node)) do
        [{tag, attr_value(node, "id"), tokens} | acc]
      else
        acc
      end

    child_in_flex_wrap? =
      if out_of_flow? do
        enables_flex_wrap?(tokens, style)
      else
        in_flex_wrap? or enables_flex_wrap?(tokens, style)
      end

    Enum.reduce(children, acc, fn child, inner_acc ->
      collect_wrapped_invisible_action_rows(child, child_in_flex_wrap?, inner_acc)
    end)
  end

  defp collect_wrapped_invisible_action_rows(_other, _in_flex_wrap?, acc), do: acc

  defp hides_interaction_on_mobile?(tokens, style) do
    inline_display_none?(style) or
      inline_visibility_hidden?(style) or
      inline_opacity_zero?(style) or
      inline_pointer_events_none?(style) or
      mobile_opacity_zero?(tokens, style) or
      Enum.any?(tokens, fn token ->
        token in [
          "pointer-events-none",
          "invisible",
          "hidden",
          "sr-only",
          "max-sm:pointer-events-none",
          "max-sm:invisible",
          "max-sm:hidden",
          "max-md:pointer-events-none",
          "max-md:invisible",
          "max-md:hidden"
        ]
      end)
  end

  defp collect_visible_action_controls({_tag, _attrs, children} = node, hidden_ancestor?, acc) do
    now_hidden? =
      hidden_ancestor? or hides_interaction_on_mobile?(class_tokens(node), style_value(node))

    acc =
      if not now_hidden? and action_control_node?(node) do
        [node | acc]
      else
        acc
      end

    Enum.reduce(children, acc, fn child, inner_acc ->
      collect_visible_action_controls(child, now_hidden?, inner_acc)
    end)
  end

  defp collect_visible_action_controls(_other, _hidden_ancestor?, acc), do: acc

  defp has_visible_selector?(root_node, selector) do
    case Floki.find(root_node, selector) do
      [] -> false
      [_ | _] -> not selector_inside_hidden?(root_node, selector, false)
    end
  end

  defp selector_inside_hidden?({_tag, _attrs, children} = node, "#" <> target_id = sel, hidden?) do
    now_hidden? =
      hidden? or
        Enum.any?(class_tokens(node), &(&1 in ["hidden", "invisible", "pointer-events-none"]))

    if attr_value(node, "id") == target_id do
      now_hidden?
    else
      Enum.any?(children, &selector_inside_hidden?(&1, sel, now_hidden?))
    end
  end

  defp selector_inside_hidden?(_, _, _), do: false

  defp find_action_menu_button(msg_node) do
    msg_node
    |> Floki.find("button[phx-click]")
    |> Enum.find(fn btn ->
      id = attr_value(btn, "id") || ""
      phx_click = attr_value(btn, "phx-click") || ""
      label = node_label(btn)

      not String.starts_with?(id, "edit-msg-") and
        not String.starts_with?(id, "delete-msg-") and
        (Regex.match?(~r/(menu|actions|more|options)/i, id) or
           Regex.match?(~r/(menu|actions|more|options|toggle_actions)/i, phx_click) or
           Regex.match?(~r/(more|actions|menu|options|•••|⋯|…|⋮|\.\.\.)/i, label))
    end)
    |> case do
      nil -> :none
      btn -> {:ok, btn}
    end
  end

  defp find_confirm_delete_in_doc(doc, message_id) do
    case Floki.find(doc, "#confirm-delete-msg-#{message_id}") do
      [found | _] ->
        {"#confirm-delete-msg-#{message_id}", found}

      [] ->
        find_semantic_confirm_delete(doc, "#chat-modal", message_id) ||
          find_semantic_confirm_delete(doc, ~s([role="dialog"]), message_id) ||
          find_semantic_confirm_delete(doc, ~s([id*="modal"]), message_id) ||
          find_semantic_confirm_delete(doc, "#messages-#{message_id}", message_id)
    end
  end

  defp find_semantic_confirm_delete(doc, scope_sel, message_id) do
    if scope_sel == "#messages-#{message_id}" do
      find_inline_semantic_confirm_delete(doc, scope_sel, message_id)
    else
      doc
      |> Floki.find("#{scope_sel} button[phx-click]")
      |> Enum.find(fn btn ->
        id = attr_value(btn, "id") || ""
        raw_click = attr_value(btn, "phx-click") || ""
        click_event = phx_click_event_name(raw_click)
        label = node_label(btn)

        id != "delete-msg-#{message_id}" and
          id != "cancel-delete-msg-#{message_id}" and
          not cancel_delete_candidate?(click_event, label) and
          (Regex.match?(~r/(confirm|delete)/i, click_event) or
             Regex.match?(~r/(?:\bconfirm|\bdelete\b|\byes\b)/i, label))
      end)
      |> case do
        nil -> nil
        btn -> {scope_sel, btn}
      end
    end
  end

  defp find_inline_semantic_confirm_delete(doc, scope_sel, message_id) do
    case Floki.find(doc, scope_sel) do
      [] ->
        nil

      [msg_node | _] ->
        visible_buttons = collect_visible_buttons_in_subtree(msg_node, true)

        delete_trigger_clicks =
          case Floki.find(msg_node, "#delete-msg-#{message_id}") do
            [del_btn | _] ->
              raw = attr_value(del_btn, "phx-click") || ""
              ev = phx_click_event_name(raw)
              Enum.reject([raw, ev], &(&1 == ""))

            [] ->
              []
          end

        has_cancel_control? =
          Floki.find(msg_node, "#cancel-delete-msg-#{message_id}") != [] or
            Enum.any?(visible_buttons, &inline_cancel_delete_button?(&1, message_id))

        visible_buttons
        |> Enum.find(fn btn ->
          id = attr_value(btn, "id") || ""
          raw_click = attr_value(btn, "phx-click") || ""
          click_event = phx_click_event_name(raw_click)
          label = node_label(btn)

          not_trigger_or_cancel? =
            id != "delete-msg-#{message_id}" and
              id != "cancel-delete-msg-#{message_id}" and
              not cancel_delete_candidate?(click_event, label) and
              raw_click not in delete_trigger_clicks and
              click_event not in delete_trigger_clicks and
              not step1_or_unrelated_click?(click_event)

          explicit_confirm_signal? =
            Regex.match?(~r/(?:\b|_)confirm/i, "#{id} #{click_event} #{label}") or
              Regex.match?(~r/\byes\b/i, label)

          paired_delete_signal? =
            has_cancel_control? and
              (Regex.match?(~r/(confirm|delete)/i, click_event) or
                 Regex.match?(~r/(?:\bconfirm|\bdelete\b|\byes\b)/i, label))

          not_trigger_or_cancel? and (explicit_confirm_signal? or paired_delete_signal?)
        end)
        |> case do
          nil -> nil
          btn -> {scope_sel, btn}
        end
    end
  end

  defp find_semantic_cancel_delete(doc, scope_sel, message_id) do
    if scope_sel == "#messages-#{message_id}" do
      case Floki.find(doc, scope_sel) do
        [] ->
          nil

        [msg_node | _] ->
          msg_node
          |> collect_visible_buttons_in_subtree(true)
          |> Enum.find(&inline_cancel_delete_button?(&1, message_id))
          |> case do
            nil -> nil
            btn -> {scope_sel, btn}
          end
      end
    else
      candidates =
        doc
        |> Floki.find("#{scope_sel} button[phx-click]")
        |> Enum.filter(fn btn ->
          id = attr_value(btn, "id") || ""
          raw_click = attr_value(btn, "phx-click") || ""
          click_event = phx_click_event_name(raw_click)
          label = node_label(btn)

          id != "delete-msg-#{message_id}" and
            id != "confirm-delete-msg-#{message_id}" and
            cancel_delete_candidate?(click_event, label)
        end)

      picked =
        Enum.find(candidates, fn btn ->
          click_event = btn |> attr_value("phx-click") |> phx_click_event_name()
          label = node_label(btn)
          Regex.match?(~r/cancel/i, click_event) or Regex.match?(~r/cancel/i, label)
        end) || List.first(candidates)

      case picked do
        nil -> nil
        btn -> {scope_sel, btn}
      end
    end
  end

  defp collect_visible_buttons_in_subtree(root_node, skip_edit_form?) do
    root_node
    |> do_collect_visible_buttons(skip_edit_form?, [])
    |> Enum.reverse()
  end

  defp do_collect_visible_buttons({tag, attrs, children} = node, skip_edit_form?, acc) do
    tokens = class_tokens(node)
    style = style_value(node)

    skip_node? =
      mobile_hidden_container?(tokens, style) or
        (skip_edit_form? and attr_value(node, "id") == "edit-message-form")

    if skip_node? do
      acc
    else
      acc =
        if tag == "button" and List.keymember?(attrs, "phx-click", 0) do
          [node | acc]
        else
          acc
        end

      Enum.reduce(children, acc, fn child, inner_acc ->
        do_collect_visible_buttons(child, skip_edit_form?, inner_acc)
      end)
    end
  end

  defp do_collect_visible_buttons(_other, _skip_edit_form?, acc), do: acc

  defp mobile_hidden_container?(tokens, style) do
    inline_display_none?(style) or
      ("hidden" in tokens and not has_unprefixed_display_class?(tokens)) or
      "max-sm:hidden" in tokens or
      "max-md:hidden" in tokens
  end

  defp has_unprefixed_display_class?(tokens) do
    Enum.any?(tokens, fn token ->
      Regex.match?(
        ~r/^(?:block|inline-block|inline|flex|inline-flex|grid|inline-grid|table|table-[a-z-]+|contents|flow-root|list-item)$/,
        token
      )
    end)
  end

  defp phx_click_event_name(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if String.starts_with?(trimmed, "[") do
      case JSON.decode(trimmed) do
        {:ok, commands} when is_list(commands) ->
          Enum.find_value(commands, "", fn
            ["push", %{"event" => ev}] when is_binary(ev) -> ev
            _ -> nil
          end)

        _ ->
          trimmed
      end
    else
      trimmed
    end
  end

  defp phx_click_event_name(_), do: ""

  defp cancel_delete_candidate?(click_event, label) do
    Regex.match?(~r/\b(cancel|close|keep|no|dismiss)\b/i, label) or
      Regex.match?(~r/cancel/i, click_event) or
      (Regex.match?(~r/(close|keep|dismiss)/i, click_event) and
         not Regex.match?(~r/confirm/i, click_event))
  end

  defp step1_or_unrelated_click?(click_event) do
    Regex.match?(
      ~r/(request|ask|open|prompt|start|prepare|toggle|init|show)_?(?:(?:confirm_?)?delete|delete_?confirm)/i,
      click_event
    ) or
      Regex.match?(
        ~r/(jump|scroll|reply|react|edit|menu|toggle_actions|lightbox|preview)/i,
        click_event
      )
  end

  defp inline_cancel_delete_button?(btn, message_id) do
    id = attr_value(btn, "id") || ""
    raw_click = attr_value(btn, "phx-click") || ""
    click_event = phx_click_event_name(raw_click)
    label = node_label(btn)

    id != "delete-msg-#{message_id}" and
      id != "confirm-delete-msg-#{message_id}" and
      not Regex.match?(~r/(edit|reply)/i, click_event) and
      (id == "cancel-delete-msg-#{message_id}" or
         Regex.match?(~r/cancel/i, click_event) or
         Regex.match?(~r/\b(cancel|keep|dismiss|no)\b/i, label))
  end

  defp find_emoji_button(root, emoji) do
    root
    |> Floki.find("button[phx-click]")
    |> Enum.find(fn btn ->
      attr_value(btn, "phx-value-emoji") == emoji or
        String.contains?(Floki.text(btn, sep: " "), emoji) or
        String.contains?(attr_value(btn, "aria-label") || "", emoji)
    end)
    |> case do
      nil -> :none
      btn -> {:ok, btn}
    end
  end

  defp find_reaction_pill_button(root, emoji) do
    candidates =
      root
      |> Floki.find("button[phx-click]")
      |> Enum.filter(fn btn ->
        attr_value(btn, "phx-value-emoji") == emoji or
          String.contains?(Floki.text(btn, sep: " "), emoji) or
          String.contains?(attr_value(btn, "aria-label") || "", emoji)
      end)

    counted =
      Enum.find(candidates, fn btn ->
        text = Floki.text(btn, sep: " ")
        String.contains?(text, emoji) and Regex.match?(~r/\b\d+\b/, text)
      end)

    cond do
      counted != nil -> {:ok, counted, true}
      candidates != [] -> {:ok, hd(candidates), false}
      true -> :none
    end
  end

  defp find_scoped_lightbox_close(doc, non_aside) do
    scopes = [~s([id*="lightbox"]), ~s([role="dialog"]), "#chat-modal"]

    Enum.find_value(scopes, fn scope_sel ->
      buttons =
        non_aside
        |> Floki.find("#{scope_sel} button[phx-click]")
        |> Enum.filter(&lightbox_close_candidate?(&1, true))

      case pick_best_lightbox_node(doc, scope_sel, buttons) do
        {:ok, node, extra} ->
          {scope_sel, node, extra}

        :none ->
          divs =
            non_aside
            |> Floki.find("#{scope_sel} div[phx-click]")
            |> Enum.filter(&lightbox_close_candidate?(&1, false))

          case pick_best_lightbox_node(doc, scope_sel, divs) do
            {:ok, node, extra} -> {scope_sel, node, extra}
            :none -> nil
          end
      end
    end)
  end

  defp find_unscoped_lightbox_close(doc, non_aside) do
    buttons =
      non_aside
      |> Floki.find("button[phx-click]")
      |> Enum.filter(&lightbox_close_candidate?(&1, false))

    case pick_best_lightbox_node(doc, "", buttons) do
      {:ok, node, extra} ->
        {"", node, extra}

      :none ->
        divs =
          non_aside
          |> Floki.find("div[phx-click]")
          |> Enum.filter(&lightbox_close_candidate?(&1, false))

        case pick_best_lightbox_node(doc, "", divs) do
          {:ok, node, extra} -> {"", node, extra}
          :none -> nil
        end
    end
  end

  defp lightbox_close_candidate?(node, scoped_modal?) do
    phx_click = attr_value(node, "phx-click") || ""
    id = attr_value(node, "id") || ""
    label = node_label(node)

    excluded_drawer? =
      id in ["mobile-drawer-backdrop", "close-nav-drawer-btn", "close-users-drawer-btn"]

    not excluded_drawer? and
      (Regex.match?(~r/(close|dismiss).*(lightbox|image)/i, phx_click) or
         Regex.match?(~r/(close|dismiss).*(lightbox|image)/i, id) or
         phx_click == "close_overlays" or
         (scoped_modal? and Regex.match?(~r/^(?:close|dismiss)/i, phx_click)) or
         (phx_click == "close_modal" and
            (scoped_modal? or Regex.match?(~r/(close|cancel|×|x)/i, label))))
  end

  defp lightbox_extra_selector(node) do
    id = attr_value(node, "id") || ""
    phx_click = attr_value(node, "phx-click") || ""

    if id == "" and phx_click == "close_overlays" do
      ":not(#close-nav-drawer-btn):not(#close-users-drawer-btn)"
    else
      ""
    end
  end

  defp pick_best_lightbox_node(_doc, _scope_sel, []), do: :none

  defp pick_best_lightbox_node(doc, scope_sel, nodes) do
    best =
      Enum.min_by(nodes, fn {tag, attrs, _children} = node ->
        id = attr_value(node, "id") || ""
        extra = lightbox_extra_selector(node)
        selector = build_node_selector(scope_sel, tag, attrs, extra)
        matches = Floki.find(doc, selector)

        has_label_attr? =
          (attr_value(node, "aria-label") || attr_value(node, "title") || "") != ""

        text = node |> Floki.text(sep: " ") |> String.trim()
        text_regex = whitespace_tolerant_text_regex(node)
        unique_by_text? = count_regex_matches(matches, text_regex) == 1

        cond do
          id != "" -> 0
          length(matches) == 1 and has_label_attr? -> 1
          length(matches) == 1 -> 2
          unique_by_text? and text != "" -> 3
          unique_by_text? -> 4
          length(Floki.find(doc, "#{selector}:first-of-type")) == 1 -> 5
          true -> 6
        end
      end)

    {:ok, best, lightbox_extra_selector(best)}
  end

  defp find_reaction_picker_button(msg_node) do
    msg_node
    |> Floki.find("button[phx-click]")
    |> Enum.find(fn btn ->
      id = attr_value(btn, "id") || ""
      phx_click = attr_value(btn, "phx-click") || ""
      label = node_label(btn)
      text = String.trim(Floki.text(btn))

      not String.starts_with?(id, "edit-msg-") and
        not String.starts_with?(id, "delete-msg-") and
        not String.starts_with?(id, "reply-msg-") and
        is_nil(attr_value(btn, "phx-value-emoji")) and
        (Regex.match?(~r/(react|picker|emoji)/i, phx_click) or
           Regex.match?(~r/(react|picker|emoji)/i, id) or
           Regex.match?(~r/(add reaction|react|emoji)/i, label) or
           text == "+")
    end)
    |> case do
      nil -> :none
      btn -> {:ok, btn}
    end
  end

  defp find_reply_button(msg_node, message_id) do
    msg_node
    |> Floki.find("button[phx-click]")
    |> Enum.find(fn btn ->
      id = attr_value(btn, "id") || ""
      phx_click = attr_value(btn, "phx-click") || ""
      label = node_label(btn)

      id == "reply-msg-#{message_id}" or
        (Regex.match?(~r/reply/i, phx_click) and
           not Regex.match?(~r/(cancel|clear|jump|scroll)/i, phx_click)) or
        Regex.match?(~r/\breply\b/i, label)
    end)
    |> case do
      nil -> :none
      btn -> {:ok, btn}
    end
  end

  defp node_label(node) do
    [
      attr_value(node, "aria-label"),
      attr_value(node, "title"),
      Floki.text(node)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.trim()
  end

  defp click_discovered_button!(lv, scope_sel, {tag, attrs, _children} = node, _desc, opts \\ []) do
    case attr_value(node, "id") do
      id when is_binary(id) and id != "" ->
        lv |> element("##{id}") |> render_click()

      _ ->
        doc = Keyword.get_lazy(opts, :doc, fn -> Floki.parse_document!(render(lv)) end)
        extra_selector = Keyword.get(opts, :extra_selector, "")
        explicit_text_filter = Keyword.get(opts, :text_filter)

        selector = build_node_selector(scope_sel, tag, attrs, extra_selector)
        matches = Floki.find(doc, selector)

        cond do
          length(matches) <= 1 ->
            lv |> element(selector) |> render_click()

          explicit_text_filter != nil ->
            lv |> element(selector, explicit_text_filter) |> render_click()

          true ->
            click_disambiguated_element!(lv, doc, selector, matches, node)
        end
    end
  end

  defp build_node_selector(scope_sel, tag, attrs, extra_selector) do
    attr_filters =
      attrs
      |> Enum.filter(fn {k, v} ->
        is_binary(v) and
          not String.contains?(v, ["\n", "\r"]) and
          (k == "phx-click" or String.starts_with?(k, "phx-value-") or
             (k in ["aria-label", "title", "src"] and v != ""))
      end)
      |> Enum.map_join("", fn {k, v} -> ~s([#{k}="#{escape_attr(v)}"]) end)

    prefix = if scope_sel == "", do: "", else: "#{scope_sel} "
    "#{prefix}#{tag}#{attr_filters}#{extra_selector}"
  end

  defp click_disambiguated_element!(lv, doc, selector, matches, node) do
    text_regex = whitespace_tolerant_text_regex(node)

    cond do
      count_regex_matches(matches, text_regex) == 1 ->
        lv |> element(selector, text_regex) |> render_click()

      length(Floki.find(doc, "#{selector}:first-of-type")) == 1 ->
        lv |> element("#{selector}:first-of-type") |> render_click()

      true ->
        lv |> element(selector, text_regex) |> render_click()
    end
  end

  defp whitespace_tolerant_text_regex(node) do
    segments =
      node
      |> Floki.text(sep: "\n")
      |> String.split(~r/\s+/, trim: true)

    case segments do
      [] ->
        ~r/\A\s*\z/u

      parts ->
        pattern = Enum.map_join(parts, "\\s*", &Regex.escape/1)
        Regex.compile!("\\A\\s*" <> pattern <> "\\s*\\z", "u")
    end
  end

  defp count_regex_matches(nodes, regex) do
    Enum.count(nodes, fn n ->
      text = n |> Floki.text(sep: " ") |> String.trim()
      Regex.match?(regex, text)
    end)
  end

  defp escape_attr(val) do
    val |> to_string() |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
  end
end
