defmodule Freechat.TUI.MessageTagsTest do
  use ExUnit.Case, async: true

  alias Freechat.TUI.MessageTags

  describe "new/0, new/1, assign/2, and assign_many/2" do
    test "assigns monotonic #1..#N tags and preserves idempotency" do
      empty = MessageTags.new()
      assert empty == %MessageTags{next_tag: 1, id_to_tag: %{}, tag_to_id: %{}}

      tags = MessageTags.new([%{id: "m1"}, %{id: "m2"}, %{id: "m3"}])
      assert tags.next_tag == 4
      assert MessageTags.tag_for(tags, "m1") == 1
      assert MessageTags.tag_for(tags, "m2") == 2
      assert MessageTags.tag_for(tags, "m3") == 3
      assert MessageTags.id_for(tags, 1) == "m1"
      assert MessageTags.id_for(tags, 2) == "m2"
      assert MessageTags.id_for(tags, 3) == "m3"

      # Re-assigning an existing ID is idempotent and does not advance next_tag
      assert MessageTags.assign(tags, "m2") == tags
      assert MessageTags.assign(tags, nil) == tags

      # Appending a new message gets #4
      tags = MessageTags.assign(tags, "m4")
      assert MessageTags.tag_for(tags, "m4") == 4
      assert MessageTags.id_for(tags, 4) == "m4"
      assert tags.next_tag == 5
    end

    test "assign_many/2 keeps existing tags stable across /older prepends" do
      initial = [%{id: "m10"}, %{id: "m11"}, %{id: "m12"}]
      tags = MessageTags.new(initial)

      older = [%{id: "m8"}, %{id: "m9"}]
      tags = MessageTags.assign_many(tags, older ++ initial)

      # Previously visible tags NEVER shift
      assert MessageTags.tag_for(tags, "m10") == 1
      assert MessageTags.tag_for(tags, "m11") == 2
      assert MessageTags.tag_for(tags, "m12") == 3

      # Prepended older messages receive new monotonic tags
      assert MessageTags.tag_for(tags, "m8") == 4
      assert MessageTags.tag_for(tags, "m9") == 5
      assert tags.next_tag == 6

      # Supports plain binary IDs as well
      tags = MessageTags.assign_many(tags, ["m10", "m13"])
      assert MessageTags.tag_for(tags, "m13") == 6
    end

    test "ignores empty-string and non-binary IDs in assign/2 and assign_many/2" do
      tags = MessageTags.new([%{id: "m1"}])

      assert MessageTags.assign(tags, 123) == tags
      assert MessageTags.assign(tags, :atom) == tags
      assert MessageTags.assign(tags, "") == tags
      assert MessageTags.tag_for(tags, "") == nil
      assert tags.next_tag == 2

      updated =
        MessageTags.assign_many(tags, [
          %{id: 123},
          %{id: ""},
          %{id: nil},
          "",
          :bad,
          nil,
          %{id: "m2"}
        ])

      assert MessageTags.tag_for(updated, "m1") == 1
      assert MessageTags.tag_for(updated, "m2") == 2
      assert MessageTags.tag_for(updated, "") == nil
      assert updated.next_tag == 3
    end
  end

  describe "delete/2" do
    test "retires deleted tag numbers without compacting or reusing them" do
      tags =
        MessageTags.new([%{id: "m1"}, %{id: "m2"}, %{id: "m3"}])
        |> MessageTags.delete("m2")

      assert MessageTags.tag_for(tags, "m1") == 1
      assert MessageTags.tag_for(tags, "m2") == nil
      assert MessageTags.tag_for(tags, "m3") == 3
      assert MessageTags.id_for(tags, 2) == nil
      assert tags.next_tag == 4

      # Deleting unknown or nil ID is a no-op
      assert MessageTags.delete(tags, "unknown") == tags
      assert MessageTags.delete(tags, nil) == tags

      # Next assigned message receives #4, never reusing retired #2
      tags = MessageTags.assign(tags, "m4")
      assert MessageTags.tag_for(tags, "m4") == 4
      assert MessageTags.id_for(tags, 2) == nil
    end
  end

  describe "parse_tag/1 and numeric_tag_token?/1" do
    test "parse_tag/1 strictly accepts positive #N tokens" do
      assert MessageTags.parse_tag("#1") == {:ok, 1}
      assert MessageTags.parse_tag("#42") == {:ok, 42}
      assert MessageTags.parse_tag("#999999") == {:ok, 999_999}

      for invalid <- ["#0", "#00", "#-1", "#+1", "#1a", "# 1", "1", "#general", "#", "", nil, 1] do
        assert MessageTags.parse_tag(invalid) == :error
      end
    end

    test "numeric_tag_token?/1 distinguishes numeric tag tokens from room names and text" do
      for token <- ["#0", "#-1", "#1", "#42", "#999"] do
        assert MessageTags.numeric_tag_token?(token) == true
      end

      for non_numeric <- ["#general", "#1a", "#+1", "1", "#", "", "hello", nil, 42] do
        assert MessageTags.numeric_tag_token?(non_numeric) == false
      end
    end
  end

  describe "resolve_message/3" do
    test "resolves integer tags and #N tokens to matching messages" do
      messages = [%{id: "m1", body: "first"}, %{id: "m2", body: "second"}]
      tags = MessageTags.new(messages)

      assert MessageTags.resolve_message(tags, messages, 1) == {:ok, %{id: "m1", body: "first"}}

      assert MessageTags.resolve_message(tags, messages, "#2") ==
               {:ok, %{id: "m2", body: "second"}}

      assert MessageTags.resolve_message(tags, messages, 99) == :error
      assert MessageTags.resolve_message(tags, messages, "#0") == :error
      assert MessageTags.resolve_message(tags, messages, "#general") == :error

      # Returns :error when tag was retired or message is no longer in list
      retired = MessageTags.delete(tags, "m1")
      assert MessageTags.resolve_message(retired, messages, 1) == :error
      assert MessageTags.resolve_message(tags, [%{id: "m2", body: "second"}], 1) == :error

      # Safely ignores non-map entries in messages without raising BadMapError
      mixed_messages = [nil, "bad", 42, %{body: "no_id"}, %{id: "m1", body: "first"}]

      assert MessageTags.resolve_message(tags, mixed_messages, 1) ==
               {:ok, %{id: "m1", body: "first"}}

      assert MessageTags.resolve_message(tags, [nil, "bad"], 1) == :error
    end

    test "tag_for/2 and id_for/2 return nil for invalid inputs" do
      tags = MessageTags.new([%{id: "m1"}])
      assert MessageTags.tag_for(tags, nil) == nil
      assert MessageTags.id_for(tags, 0) == nil
      assert MessageTags.id_for(tags, -1) == nil
      assert MessageTags.id_for(tags, "#1") == nil
    end
  end
end
