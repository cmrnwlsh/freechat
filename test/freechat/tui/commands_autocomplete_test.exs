defmodule Freechat.TUI.CommandsAutocompleteTest do
  use ExUnit.Case, async: true

  alias Freechat.TUI.{Autocomplete, Commands}

  describe "Commands.commands/0" do
    test "preserves help at index 0, join at index 1, and registers all M5 commands" do
      cmds = Commands.commands()
      assert Enum.at(cmds, 0).name == "help"
      assert Enum.at(cmds, 0).aliases == ["h"]
      assert Enum.at(cmds, 1).name == "join"

      names = Enum.map(cmds, & &1.name)

      for required <- ~w(react reply bell nick status view imgproto edit delete members quit) do
        assert required in names
      end
    end
  end

  describe "strict command parsers" do
    test "parse_react/1 supports #N, latest fallback, and rejects invalid numeric tags" do
      assert Commands.parse_react("#3 :+1:") == {:ok, {:tag, 3}, ":+1:"}
      assert Commands.parse_react("#12 👍") == {:ok, {:tag, 12}, "👍"}
      assert Commands.parse_react(":+1:") == {:ok, :latest, ":+1:"}
      assert Commands.parse_react("👍") == {:ok, :latest, "👍"}
      assert Commands.parse_react("#️⃣") == {:ok, :latest, "#️⃣"}

      assert Commands.parse_react("#0 👍") == {:error, :invalid_tag, "#0"}
      assert Commands.parse_react("#-1 👍") == {:error, :invalid_tag, "#-1"}
      assert Commands.parse_react("#1a 👍") == {:error, :invalid_tag, "#1a"}
      assert Commands.parse_react("#3") == {:error, :usage}
      assert Commands.parse_react("") == {:error, :usage}
      assert Commands.parse_react(nil) == {:error, :usage}
      assert Commands.parse_react("foo bar") == {:error, :usage}
    end

    test "parse_reply/1 supports interactive mode, immediate replies, and rejects invalid tags" do
      assert Commands.parse_reply("") == {:ok, :latest, nil}
      assert Commands.parse_reply(nil) == {:ok, :latest, nil}
      assert Commands.parse_reply("#3") == {:ok, {:tag, 3}, nil}
      assert Commands.parse_reply("#3 hello world") == {:ok, {:tag, 3}, "hello world"}
      assert Commands.parse_reply("hello world") == {:ok, :latest, "hello world"}
      assert Commands.parse_reply("#general rocks") == {:ok, :latest, "#general rocks"}

      assert Commands.parse_reply("#0 hi") == {:error, :invalid_tag, "#0"}
      assert Commands.parse_reply("#-2 hi") == {:error, :invalid_tag, "#-2"}
    end

    test "parse_edit/1 stays backwards-compatible and strictly validates numeric tags" do
      assert Commands.parse_edit("edited tui message") == {:ok, :latest_own, "edited tui message"}
      assert Commands.parse_edit("#general rocks") == {:ok, :latest_own, "#general rocks"}
      assert Commands.parse_edit("#3 fixed typo") == {:ok, {:tag, 3}, "fixed typo"}

      assert Commands.parse_edit("#3") == {:error, :usage}
      assert Commands.parse_edit("") == {:error, :usage}
      assert Commands.parse_edit("#0 hack") == {:error, :invalid_tag, "#0"}
      assert Commands.parse_edit("#-5 hack") == {:error, :invalid_tag, "#-5"}
    end

    test "parse_delete/1 and parse_view/1 reject unexpected or invalid arguments" do
      assert Commands.parse_delete("") == {:ok, :latest_own}
      assert Commands.parse_delete("#4") == {:ok, {:tag, 4}}
      assert Commands.parse_delete("#0") == {:error, :invalid_tag, "#0"}
      assert Commands.parse_delete("#-1") == {:error, :invalid_tag, "#-1"}
      assert Commands.parse_delete("#4 extra") == {:error, :usage}
      assert Commands.parse_delete("not_a_tag") == {:error, :usage}

      assert Commands.parse_view("") == {:ok, :latest_with_attachment}
      assert Commands.parse_view("#2") == {:ok, {:tag, 2}}
      assert Commands.parse_view("#0") == {:error, :invalid_tag, "#0"}
      assert Commands.parse_view("#-3") == {:error, :invalid_tag, "#-3"}
      assert Commands.parse_view("foo") == {:error, :usage}
    end

    test "parse_bell/1, parse_nick/1, parse_status/1, and parse_imgproto/1 validate cleanly" do
      assert Commands.parse_bell("") == {:ok, :show}
      assert Commands.parse_bell("on") == {:ok, :mentions}
      assert Commands.parse_bell("ON") == {:ok, :mentions}
      assert Commands.parse_bell("off") == {:ok, :off}
      assert Commands.parse_bell("mentions") == {:ok, :mentions}
      assert Commands.parse_bell("all") == {:ok, :all}
      assert Commands.parse_bell("loud") == {:error, :invalid_mode, "loud"}

      assert Commands.parse_nick("") == {:ok, :show}
      assert Commands.parse_nick("clear") == {:ok, nil}
      assert Commands.parse_nick("CLEAR") == {:ok, nil}
      assert Commands.parse_nick("Captain Alice") == {:ok, "Captain Alice"}

      assert Commands.parse_status("") == {:ok, :show}
      assert Commands.parse_status("clear") == {:ok, nil}
      assert Commands.parse_status("In a meeting") == {:ok, "In a meeting"}

      assert Commands.parse_imgproto("") == {:ok, :show}
      assert Commands.parse_imgproto("AUTO") == {:ok, :auto}
      assert Commands.parse_imgproto("halfblocks") == {:ok, :halfblocks}
      assert Commands.parse_imgproto("kitty") == {:ok, :kitty}
      assert Commands.parse_imgproto("sixel") == {:ok, :sixel}
      assert Commands.parse_imgproto("iterm2") == {:ok, :iterm2}
      assert Commands.parse_imgproto("off") == {:ok, :off}
      assert Commands.parse_imgproto("ascii") == {:error, :invalid_protocol, "ascii"}
    end
  end

  describe "Autocomplete" do
    defp base_state(overrides) do
      Map.merge(
        %{
          user: %{id: "u-self", username: "alice"},
          focus: :composer,
          popup: nil,
          autocomplete_dismissed: false,
          input_value: "",
          room_members: [
            %{user: %{id: "u-self", username: "alice", display_name: "Alice", status: nil}},
            %{user: %{id: "u-bob", username: "bob", display_name: "Robert", status: "Busy"}},
            %{user: %{id: "u-carol", username: "carol", display_name: "Carol", status: nil}},
            %{user: %{id: "u-dave", username: "dave", display_name: "Dave", status: nil}}
          ],
          online_users: [
            %{
              user_id: "u-self",
              username: "alice",
              display_name: "Alice",
              status: nil,
              transports: [:ssh]
            },
            %{
              user_id: "u-carol",
              username: "carol",
              display_name: "Carol",
              status: "Online!",
              transports: [:web]
            }
          ]
        },
        overrides
      )
    end

    test "matches slash commands only before first space and respects eligibility guards" do
      assert {:slash, matches} = Autocomplete.match(base_state(%{input_value: "/re"}))
      assert Enum.map(matches, & &1.name) == ["react", "reply"]

      assert Autocomplete.match(base_state(%{input_value: "/dm @bob"})) == :none
      assert Autocomplete.match(base_state(%{input_value: "/re", focus: :rooms})) == :none
      assert Autocomplete.match(base_state(%{input_value: "/re", popup: %{title: "x"}})) == :none

      assert Autocomplete.match(base_state(%{input_value: "/re", autocomplete_dismissed: true})) ==
               :none
    end

    test "merges, deduplicates, ranks online non-self -> offline non-self -> self, and caps at 8" do
      assert {:mention, %{start: 0, end: 1, query: ""}, candidates} =
               Autocomplete.match(base_state(%{input_value: "@"}))

      assert Enum.map(candidates, & &1.username) == ["carol", "bob", "dave", "alice"]
      assert hd(candidates).online? == true
      assert Enum.at(candidates, 1).online? == false

      # Matches display_name word prefix when query is non-empty
      assert {:mention, %{start: 4, end: 8, query: "rob"}, [bob]} =
               Autocomplete.match(base_state(%{input_value: "hey @rob"}))

      assert bob.username == "bob"

      # Email addresses do not trigger mention autocomplete
      assert Autocomplete.match(base_state(%{input_value: "test@bob"})) == :none

      # Caps results to 8
      many_members =
        for i <- 1..12 do
          %{user: %{id: "u-#{i}", username: "user#{i}", display_name: nil, status: nil}}
        end

      {:mention, _ctx, capped} =
        Autocomplete.match(
          base_state(%{input_value: "@u", room_members: many_members, online_users: []})
        )

      assert length(capped) == 8
    end

    test "uses real TextInput codepoint cursor and preserves surrounding text including emoji" do
      input = ExRatatui.text_input_new()
      text = "hi ❤️ @bo please check"
      :ok = ExRatatui.text_input_set_value(input, text)

      # Move cursor left past " please check" (13 codepoints) -> right after "@bo"
      for _ <- 1..13 do
        :ok = ExRatatui.text_input_handle_key(input, "left")
      end

      state = base_state(%{input: input, input_value: text})
      assert {:mention, ctx, [bob]} = Autocomplete.match(state)
      assert bob.username == "bob"
      assert ctx.query == "bo"

      {new_val, new_cursor} = Autocomplete.apply_mention_completion(text, ctx, bob)
      # Does not insert duplicate space because " please check" starts with " ",
      # and advances cursor past that existing space so autocomplete closes cleanly.
      assert new_val == "hi ❤️ @bob please check"
      assert new_cursor == ctx.start + 5

      # Placing cursor at new_cursor closes autocomplete immediately
      :ok = ExRatatui.text_input_set_value(input, new_val)

      for _ <- 1..(length(String.to_charlist(new_val)) - new_cursor) do
        :ok = ExRatatui.text_input_handle_key(input, "left")
      end

      assert Autocomplete.match(base_state(%{input: input, input_value: new_val})) == :none

      # Inserts trailing space when completing at end of string
      {end_val, end_cursor} =
        Autocomplete.apply_mention_completion("hey @bo", %{start: 4, end: 7, query: "bo"}, bob)

      assert end_val == "hey @bob "
      assert end_cursor == 9
    end

    test "mid-string @mention completion closes autocomplete across ASCII, emoji, ZWJ, multi-mention, and trailing space" do
      cases = [
        {"hey @bo please review", 14, "hey @bob please review"},
        {"hi 🚀 @bo world", 6, "hi 🚀 @bob world"},
        {"hi 👨‍👩‍👧‍👦 @bo world", 6, "hi 👨‍👩‍👧‍👦 @bob world"},
        {"hi @ca @bo world", 10, "hi @carol @bo world"},
        {"hi @bo ", 1, "hi @bob "}
      ]

      for {text, left_steps, expected_val} <- cases do
        input = ExRatatui.text_input_new()
        :ok = ExRatatui.text_input_set_value(input, text)

        for _ <- 1..left_steps do
          :ok = ExRatatui.text_input_handle_key(input, "left")
        end

        state = base_state(%{input: input, input_value: text})
        assert {:mention, ctx, [candidate | _]} = Autocomplete.match(state)

        {new_val, new_cursor} = Autocomplete.apply_mention_completion(text, ctx, candidate)
        assert new_val == expected_val

        :ok = ExRatatui.text_input_set_value(input, new_val)
        steps_left = max(length(String.to_charlist(new_val)) - new_cursor, 0)

        if steps_left > 0 do
          for _ <- 1..steps_left do
            :ok = ExRatatui.text_input_handle_key(input, "left")
          end
        end

        assert ExRatatui.text_input_cursor(input) == new_cursor
        assert Autocomplete.match(base_state(%{input: input, input_value: new_val})) == :none
      end
    end

    test "excludes globally online non-members while ranking online members first and respecting cleared metadata" do
      state =
        base_state(%{
          input_value: "@",
          online_users: [
            %{
              user_id: "u-self",
              username: "alice",
              display_name: "Alice",
              status: nil,
              transports: [:ssh]
            },
            %{
              user_id: "u-carol",
              username: "carol",
              display_name: nil,
              status: nil,
              transports: [:web]
            },
            %{
              user_id: "u-bob",
              username: "bob",
              transports: [:web]
            },
            %{
              user_id: "u-outsider",
              username: "outsider",
              display_name: "Global Outsider",
              status: "In #general",
              transports: [:web]
            }
          ]
        })

      assert {:mention, _ctx, candidates} = Autocomplete.match(state)
      usernames = Enum.map(candidates, & &1.username)

      # Outsider is excluded even though globally online; online members rank before offline dave; self last
      refute "outsider" in usernames
      assert usernames == ["bob", "carol", "dave", "alice"]

      # Direct prefix search for outsider returns :none
      assert Autocomplete.match(%{state | input_value: "@out"}) == :none
      assert Autocomplete.match(%{state | input_value: "@Global"}) == :none

      # Carol's explicit nil display_name/status from online_users is preserved (not resurrected from room_members)
      carol = Enum.find(candidates, &(&1.username == "carol"))
      assert carol.online? == true
      assert carol.display_name == nil
      assert carol.status == nil

      # Bob's minimal online_users entry (keys omitted) falls back to room_members metadata and marks online?: true
      bob = Enum.find(candidates, &(&1.username == "bob"))
      assert bob.online? == true
      assert bob.display_name == "Robert"
      assert bob.status == "Busy"

      dave = Enum.find(candidates, &(&1.username == "dave"))
      assert dave.online? == false
    end

    test "ranks exact username query ahead of online longer-prefix matches while preserving partial ordering" do
      state =
        base_state(%{
          user: %{id: "u-viewer", username: "viewer"},
          room_members: [
            %{user: %{id: "u-viewer", username: "viewer", display_name: "Viewer", status: nil}},
            %{user: %{id: "u-alice", username: "alice", display_name: "Alice", status: nil}},
            %{
              user: %{
                id: "u-alice-ops",
                username: "alice_ops",
                display_name: "Alice Ops",
                status: nil
              }
            },
            %{user: %{id: "u-al-z", username: "alice_z", display_name: "Alice Z", status: nil}}
          ],
          online_users: [
            %{
              user_id: "u-viewer",
              username: "viewer",
              display_name: "Viewer",
              status: nil,
              transports: [:ssh]
            },
            %{
              user_id: "u-alice-ops",
              username: "alice_ops",
              display_name: "Alice Ops",
              status: "On call",
              transports: [:web]
            }
          ]
        })

      # Empty "@" preserves online non-self -> offline non-self -> self
      assert {:mention, %{query: ""}, empty_candidates} =
               Autocomplete.match(%{state | input_value: "@"})

      assert Enum.map(empty_candidates, & &1.username) == [
               "alice_ops",
               "alice",
               "alice_z",
               "viewer"
             ]

      # Partial "@al" preserves online non-self -> offline non-self
      assert {:mention, %{query: "al"}, partial_candidates} =
               Autocomplete.match(%{state | input_value: "@al"})

      assert Enum.map(partial_candidates, & &1.username) == ["alice_ops", "alice", "alice_z"]

      # Exact "@alice" (and uppercase "@ALICE") ranks offline exact match ahead of online "alice_ops"
      assert {:mention, %{query: "alice"}, exact_candidates} =
               Autocomplete.match(%{state | input_value: "@alice"})

      assert Enum.map(exact_candidates, & &1.username) == ["alice", "alice_ops", "alice_z"]

      assert {:mention, %{query: "alice"}, upper_candidates} =
               Autocomplete.match(%{state | input_value: "@ALICE"})

      assert Enum.map(upper_candidates, & &1.username) == ["alice", "alice_ops", "alice_z"]
    end
  end
end
