defmodule FreechatWeb.JSComposerTest do
  use ExUnit.Case, async: true

  @mentions_module Path.expand("../../assets/js/mentions.js", __DIR__)

  defp run_node_script(script) do
    case System.cmd("node", ["--input-type=module", "-e", script], stderr_to_stdout: true) do
      {output, 0} -> output
      {output, code} -> flunk("node exited with #{code}:\n#{output}")
    end
  end

  test "exact username priority, query-change index reset, and Enter-vs-Tab mention parity (T5-W8)" do
    script = """
    import assert from "node:assert/strict";
    import {
      applyMentionSelection,
      filterMentionCandidates,
      findMentionContext,
      resolveMentionIndex,
      resolveMentionKeyAction
    } from "file://#{@mentions_module}";

    const candidates = [
      {username: "alice_ops", display_name: "Alice Ops", online: true},
      {username: "alice", display_name: "Alice", online: false},
      {username: "bob", display_name: "Robert Ops", online: true}
    ];

    // 1. Exact username ranks ahead of online prefix match
    const exactFiltered = filterMentionCandidates(candidates, "alice");
    assert.deepEqual(exactFiltered.map((c) => c.username), ["alice", "alice_ops"]);

    // 2. Typing character-by-character @a -> @al -> @ali -> @alic -> @alice resets index to 0 (no hidden prevSelected jump)
    let mentionOpen = false;
    let lastMentionQuery = null;
    let mentionIndex = 0;
    let filtered = [];

    for (const typed of ["@a", "@al", "@ali", "@alic", "@alice"]) {
      const ctx = findMentionContext(`hi ${typed}`, (`hi ${typed}`).length, (`hi ${typed}`).length);
      assert.ok(ctx);
      const prevSelected = mentionOpen && filtered[mentionIndex] ? filtered[mentionIndex].username : null;
      const nextFiltered = filterMentionCandidates(candidates, ctx.query);
      mentionIndex = resolveMentionIndex({
        mentionOpen,
        lastMentionQuery,
        currentQuery: ctx.query,
        prevSelected,
        filtered: nextFiltered
      });
      filtered = nextFiltered;
      lastMentionQuery = ctx.query;
      mentionOpen = true;
    }

    assert.equal(mentionIndex, 0);
    assert.equal(filtered[mentionIndex].username, "alice");

    // 3. Pressing Enter on exact @alice submits instead of intercepting to complete
    const exactCtx = findMentionContext("hi @alice", 9, 9);
    assert.deepEqual(
      resolveMentionKeyAction({
        key: "Enter",
        mentionIndex: 0,
        filteredCandidates: filtered,
        mentionContext: exactCtx
      }),
      {action: "submit_exact"}
    );

    // 4. Pressing Tab on exact @alice still completes with trailing space
    const tabRes = resolveMentionKeyAction({
      key: "Tab",
      mentionIndex: 0,
      filteredCandidates: filtered,
      mentionContext: exactCtx
    });
    assert.equal(tabRes.action, "select");
    assert.equal(tabRes.candidate.username, "alice");
    assert.deepEqual(applyMentionSelection("hi @alice", exactCtx, tabRes.candidate), {
      value: "hi @alice ",
      caretPos: 10
    });

    // 5. Pressing ArrowDown to alice_ops, refreshing candidates on SAME query preserves alice_ops, and Enter completes alice_ops
    const moveRes = resolveMentionKeyAction({
      key: "ArrowDown",
      mentionIndex: 0,
      filteredCandidates: filtered,
      mentionContext: exactCtx
    });
    assert.deepEqual(moveRes, {action: "move", nextIndex: 1});

    const preservedIdx = resolveMentionIndex({
      mentionOpen: true,
      lastMentionQuery: "alice",
      currentQuery: "alice",
      prevSelected: "alice_ops",
      filtered
    });
    assert.equal(preservedIdx, 1);

    const downEnterRes = resolveMentionKeyAction({
      key: "Enter",
      mentionIndex: preservedIdx,
      filteredCandidates: filtered,
      mentionContext: exactCtx
    });
    assert.equal(downEnterRes.action, "select");
    assert.equal(downEnterRes.candidate.username, "alice_ops");

    // 6. Partial prefix (@al) and display-name query (@rob) + Enter complete rather than submit
    const partialCtx = findMentionContext("hi @al", 6, 6);
    const partialFiltered = filterMentionCandidates(candidates, partialCtx.query);
    assert.equal(
      resolveMentionKeyAction({
        key: "Enter",
        mentionIndex: 0,
        filteredCandidates: partialFiltered,
        mentionContext: partialCtx
      }).action,
      "select"
    );

    const displayCtx = findMentionContext("hi @rob", 7, 7);
    const displayFiltered = filterMentionCandidates(candidates, displayCtx.query);
    const displayEnter = resolveMentionKeyAction({
      key: "Enter",
      mentionIndex: 0,
      filteredCandidates: displayFiltered,
      mentionContext: displayCtx
    });
    assert.equal(displayEnter.action, "select");
    assert.equal(displayEnter.candidate.username, "bob");

    // 7. Shift+Enter passes through to insert a newline
    assert.deepEqual(
      resolveMentionKeyAction({
        key: "Enter",
        shiftKey: true,
        mentionIndex: 0,
        filteredCandidates: filtered,
        mentionContext: exactCtx
      }),
      {action: "passthrough"}
    );

    console.log("OK");
    """

    assert String.trim(run_node_script(script)) == "OK"
  end
end
