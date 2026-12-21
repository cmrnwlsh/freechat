export const MAX_MENTION_SUGGESTIONS = 8
const MENTION_TRIGGER_REGEX = /(?:^|[\s(\[])(@([a-z0-9_-]{0,24}))$/i
const MENTION_CONTINUATION_REGEX = /^[a-z0-9_-]/i

export const parseMentionCandidates = (rawJson) => {
  if (!rawJson) return []

  try {
    const parsed = JSON.parse(rawJson)
    if (!Array.isArray(parsed)) return []
    return parsed.filter((item) => item && typeof item.username === "string" && item.username !== "")
  } catch (_err) {
    return []
  }
}

export const findMentionContext = (value, start, end) => {
  if (typeof value !== "string" || typeof start !== "number" || start !== end) return null

  const after = value.slice(start)
  if (MENTION_CONTINUATION_REGEX.test(after)) return null

  const before = value.slice(0, start)
  const match = MENTION_TRIGGER_REGEX.exec(before)
  if (!match) return null

  const token = match[1]
  const query = match[2] || ""
  return {start: start - token.length, end: start, query}
}

export const filterMentionCandidates = (candidates, query) => {
  const q = (query || "").toLowerCase()
  if (q === "") {
    return candidates.slice(0, MAX_MENTION_SUGGESTIONS)
  }

  const scored = []
  for (const candidate of candidates) {
    const uname = candidate.username.toLowerCase()
    const exactMatch = uname === q
    const unameMatch = uname.startsWith(q)
    const displayName =
      typeof candidate.display_name === "string" ? candidate.display_name.toLowerCase() : ""
    const nameTokens = displayName ? displayName.split(/\s+/).filter(Boolean) : []
    const nameMatch = nameTokens.some((token) => token.startsWith(q))

    if (unameMatch || nameMatch) {
      scored.push({candidate, exactMatch, unameMatch, online: Boolean(candidate.online), uname})
    }
  }

  scored.sort((a, b) => {
    if (a.exactMatch !== b.exactMatch) return a.exactMatch ? -1 : 1
    if (a.unameMatch !== b.unameMatch) return a.unameMatch ? -1 : 1
    if (a.online !== b.online) return a.online ? -1 : 1
    return a.uname.localeCompare(b.uname)
  })

  return scored.slice(0, MAX_MENTION_SUGGESTIONS).map((item) => item.candidate)
}

export const resolveMentionIndex = ({
  mentionOpen,
  lastMentionQuery,
  currentQuery,
  prevSelected,
  filtered
}) => {
  if (mentionOpen && lastMentionQuery === currentQuery && prevSelected) {
    const preservedIdx = filtered.findIndex((item) => item.username === prevSelected)
    if (preservedIdx >= 0) return preservedIdx
  }
  return 0
}

export const resolveMentionKeyAction = ({
  key,
  shiftKey = false,
  ctrlKey = false,
  metaKey = false,
  altKey = false,
  mentionIndex = 0,
  filteredCandidates = [],
  mentionContext = null
}) => {
  const count = filteredCandidates.length
  if (count === 0) return {action: "passthrough"}

  if (key === "ArrowDown") {
    return {action: "move", nextIndex: (mentionIndex + 1) % count}
  }

  if (key === "ArrowUp") {
    return {action: "move", nextIndex: (mentionIndex - 1 + count) % count}
  }

  if (key === "Tab") {
    return {action: "select", candidate: filteredCandidates[mentionIndex] || null}
  }

  if (key === "Enter" && !shiftKey && !ctrlKey && !metaKey && !altKey) {
    const chosen = filteredCandidates[mentionIndex] || null
    const query = (mentionContext?.query || "").toLowerCase()

    if (chosen && query !== "" && chosen.username.toLowerCase() === query) {
      return {action: "submit_exact"}
    }

    return {action: "select", candidate: chosen}
  }

  if (key === "Escape") {
    return {action: "dismiss"}
  }

  return {action: "passthrough"}
}

export const applyMentionSelection = (value, mentionContext, candidate) => {
  const {start, end} = mentionContext
  const before = value.slice(0, start)
  const after = value.slice(end)
  const insertion = `@${candidate.username}`
  const needsSpace = !after.startsWith(" ")
  const nextValue = `${before}${insertion}${needsSpace ? " " : ""}${after}`
  const nextPos = before.length + insertion.length + 1
  return {value: nextValue, caretPos: nextPos}
}
