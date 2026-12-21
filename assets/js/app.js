import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {
  applyMentionSelection,
  filterMentionCandidates,
  findMentionContext,
  parseMentionCandidates,
  resolveMentionIndex,
  resolveMentionKeyAction
} from "./mentions"

const JUMP_HIGHLIGHT_CLASSES = ["ring-2", "ring-indigo-500/70", "bg-indigo-600/25"]
const NOTIFY_STORAGE_KEY = "freechat:browser_notifications"
const NEAR_BOTTOM_THRESHOLD_PX = 180
const AUTO_SCROLL_SETTLE_TIMEOUT_MS = 600
const COMPOSER_MAX_HEIGHT_PX = 160
const IMAGE_MIME_EXTENSIONS = {
  "image/png": "png",
  "image/jpeg": "jpg",
  "image/gif": "gif",
  "image/webp": "webp"
}

const MENTION_OPTION_ACTIVE_CLASS =
  "w-full min-h-10 flex items-center justify-between gap-2 rounded-lg px-3 py-2 " +
  "text-left text-xs transition-colors cursor-pointer bg-indigo-600/30 text-white"
const MENTION_OPTION_IDLE_CLASS =
  "w-full min-h-10 flex items-center justify-between gap-2 rounded-lg px-3 py-2 " +
  "text-left text-xs transition-colors cursor-pointer text-zinc-200 hover:bg-zinc-800 hover:text-white"

const hasNotificationAPI = () =>
  typeof window !== "undefined" && typeof window.Notification !== "undefined"

const readNotifyPref = () => {
  try {
    return window.localStorage.getItem(NOTIFY_STORAGE_KEY) === "enabled"
  } catch (_err) {
    return false
  }
}

const writeNotifyPref = (enabled) => {
  try {
    window.localStorage.setItem(NOTIFY_STORAGE_KEY, enabled ? "enabled" : "disabled")
  } catch (_err) {
    // Ignore private-mode or storage quota errors; retain in-memory toggle state.
  }
}

const formatNotificationTitle = (payload) => {
  const sender =
    payload.sender_display_name ||
    (payload.sender_username ? `@${payload.sender_username}` : "Freechat")
  const roomLabel = payload.room_label || "chat"

  switch (payload.reason) {
    case "dm":
      return `DM from ${sender}`
    case "reply":
      return `${sender} replied in ${roomLabel}`
    case "mention":
      return `${sender} mentioned you in ${roomLabel}`
    default:
      return `${sender} in ${roomLabel}`
  }
}

const normalizeMimeType = (mime) =>
  typeof mime === "string" ? mime.split(";")[0].trim().toLowerCase() : ""

const normalizePastedImage = (file, index, fallbackMime = "") => {
  if (!file) return file
  const normalizedMime = normalizeMimeType(file.type) || normalizeMimeType(fallbackMime)
  const acceptedExtRegex = /\.(png|jpe?g|gif|webp)$/i
  const trimmedName = typeof file.name === "string" ? file.name.trim() : ""
  const hasAcceptedExt = trimmedName !== "" && acceptedExtRegex.test(trimmedName)
  const mimeNeedsNormalization = normalizedMime !== "" && file.type !== normalizedMime
  if (hasAcceptedExt && !mimeNeedsNormalization) return file

  const ext = IMAGE_MIME_EXTENSIONS[normalizedMime]
  if (!ext && !hasAcceptedExt) return file
  if (typeof File === "undefined") return file

  const baseName = trimmedName.replace(/\.[a-z0-9]{1,8}$/i, "")
  const filename = hasAcceptedExt
    ? trimmedName
    : `${baseName || `pasted-image-${Date.now()}-${index + 1}`}.${ext}`
  try {
    return new File([file], filename, {
      type: normalizedMime || file.type,
      lastModified: file.lastModified || Date.now()
    })
  } catch (_err) {
    return file
  }
}

const extractClipboardImages = (clipboard) => {
  if (!clipboard) return []

  const imageFiles = []
  const items = Array.from(clipboard.items || [])
  for (const item of items) {
    const itemMime = normalizeMimeType(item.type)
    if (item.kind === "file" && itemMime.startsWith("image/")) {
      const file = item.getAsFile()
      if (file) {
        imageFiles.push(normalizePastedImage(file, imageFiles.length, itemMime))
      }
    }
  }

  if (imageFiles.length === 0) {
    for (const file of Array.from(clipboard.files || [])) {
      const fileMime = normalizeMimeType(file.type)
      if (fileMime.startsWith("image/")) {
        imageFiles.push(normalizePastedImage(file, imageFiles.length, fileMime))
      }
    }
  }

  return imageFiles
}

const Hooks = {
  ChatScroll: {
    mounted() {
      this.wasNearBottom = true
      this.restoringPrepend = false
      this.prependAnchored = false
      this.prependGuardScrollTop = null
      this.autoScrolling = false
      this.autoScrollLastTop = 0
      this.autoScrollTargetHeight = null
      this.autoScrollClientHeight = null
      this.autoScrollTimer = null
      this.updateSnapshot = null
      this.highlightTimers = new Map()
      this.jumpBtn =
        this.el.parentElement?.querySelector("#jump-to-bottom-btn") ||
        document.getElementById("jump-to-bottom-btn")
      this.timeline = this.el.querySelector("#messages-timeline")

      this.onScroll = () => {
        if (this.restoringPrepend) return

        const currentTop = this.el.scrollTop

        if (this.prependGuardScrollTop !== null) {
          const guardTop = this.prependGuardScrollTop
          this.prependGuardScrollTop = null
          if (Math.abs(currentTop - guardTop) <= 1) {
            return
          }
        }

        if (this.autoScrolling) {
          if (currentTop < this.autoScrollLastTop - 1) {
            this.cancelAutoScroll()
            this.prependAnchored = false
            this.wasNearBottom = this.isNearBottom()
            this.syncJumpButton()
            return
          }

          this.autoScrollLastTop = currentTop
          const distanceFromBottom =
            this.el.scrollHeight - currentTop - this.el.clientHeight

          if (distanceFromBottom <= 2) {
            this.cancelAutoScroll()
            this.wasNearBottom = true
          } else {
            this.armAutoScrollTimeout()
            this.wasNearBottom = true
          }

          this.syncJumpButton()
          return
        }

        this.prependAnchored = false
        this.wasNearBottom = this.isNearBottom()
        this.syncJumpButton()
      }

      this.onScrollEnd = () => {
        if (!this.autoScrolling) return
        this.cancelAutoScroll()
        this.wasNearBottom = this.isNearBottom()
        this.syncJumpButton()
      }

      this.onWheel = (event) => {
        this.prependGuardScrollTop = null
        this.prependAnchored = false
        if (event.deltaY < 0 && this.autoScrolling) {
          this.cancelAutoScroll()
          this.wasNearBottom = this.isNearBottom()
          this.syncJumpButton()
        } else if (
          event.deltaY > 0 &&
          !this.wasNearBottom &&
          this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight <= 2
        ) {
          this.wasNearBottom = true
          this.syncJumpButton()
        }
      }

      this.onUserScrollInterrupt = () => {
        if (this.autoScrolling) {
          this.cancelAutoScroll()
          this.wasNearBottom = this.isNearBottom()
          this.syncJumpButton()
        }
      }

      this.onResize = () => this.handleResize()

      this.onClick = (event) => {
        const trigger = event.target?.closest?.("[data-jump-target]")
        if (!trigger || !this.el.contains(trigger)) return
        const targetId = trigger.getAttribute("data-jump-target")
        if (targetId) {
          this.jumpToMessage(targetId)
        }
      }

      this.onMediaLoad = (event) => {
        if (event.target?.tagName === "IMG" && this.wasNearBottom && !this.restoringPrepend) {
          this.scrollToBottom(true)
        }
      }

      this.onJumpClick = () => {
        this.prependGuardScrollTop = null
        this.prependAnchored = false
        this.wasNearBottom = true
        if (this.jumpBtn) this.jumpBtn.hidden = true
        this.scrollToBottom(false)
      }

      this.el.addEventListener("scroll", this.onScroll, {passive: true})
      this.el.addEventListener("scrollend", this.onScrollEnd, {passive: true})
      this.el.addEventListener("wheel", this.onWheel, {passive: true})
      this.el.addEventListener("touchstart", this.onUserScrollInterrupt, {passive: true})
      this.el.addEventListener("pointerdown", this.onUserScrollInterrupt, {passive: true})
      this.el.addEventListener("click", this.onClick)
      this.el.addEventListener("load", this.onMediaLoad, true)
      this.jumpBtn?.addEventListener("click", this.onJumpClick)
      window.addEventListener("resize", this.onResize)
      window.visualViewport?.addEventListener("resize", this.onResize)

      if (typeof ResizeObserver !== "undefined") {
        this.resizeObserver = new ResizeObserver(() => this.handleResize())
        this.resizeObserver.observe(this.el)
        if (this.timeline) {
          this.resizeObserver.observe(this.timeline)
        }
      }

      this.scrollToBottom(true)
      this.syncJumpButton()
    },
    beforeUpdate(toEl) {
      const timeline = this.el.querySelector("#messages-timeline")
      this.updateSnapshot = {
        roomId: this.el.dataset.roomId || "",
        nextRoomId: toEl?.dataset?.roomId || "",
        scrollHeight: this.el.scrollHeight,
        scrollTop: this.el.scrollTop,
        firstChildId: timeline?.firstElementChild?.id || null,
        wasNearBottom: this.wasNearBottom
      }
    },
    updated() {
      const timeline = this.el.querySelector("#messages-timeline")
      if (timeline !== this.timeline) {
        if (this.timeline && this.resizeObserver) {
          this.resizeObserver.unobserve(this.timeline)
        }
        this.timeline = timeline
        if (this.timeline && this.resizeObserver) {
          this.resizeObserver.observe(this.timeline)
        }
      }

      const snap = this.updateSnapshot
      this.updateSnapshot = null

      if (snap && snap.nextRoomId !== snap.roomId) {
        this.cancelAutoScroll()
        this.prependGuardScrollTop = null
        this.prependAnchored = false
        this.wasNearBottom = true
        this.scrollToBottom(true)
        this.syncJumpButton()
        return
      }

      const anchor = snap?.firstChildId ? document.getElementById(snap.firstChildId) : null
      const currentFirst = this.timeline?.firstElementChild || null

      if (
        snap &&
        anchor &&
        currentFirst &&
        currentFirst.id !== snap.firstChildId &&
        this.timeline.contains(anchor)
      ) {
        this.cancelAutoScroll()
        this.restoringPrepend = true
        const prevScrollTop = this.el.scrollTop
        const delta = this.el.scrollHeight - snap.scrollHeight
        this.el.scrollTop = Math.max(0, snap.scrollTop + delta)
        const hasScrollableOverflow = this.el.scrollHeight > this.el.clientHeight
        this.wasNearBottom = !hasScrollableOverflow
        this.prependAnchored = hasScrollableOverflow
        this.prependGuardScrollTop =
          hasScrollableOverflow && this.el.scrollTop !== prevScrollTop
            ? this.el.scrollTop
            : null
        this.syncJumpButton()
        this.restoringPrepend = false
        return
      }

      if (snap ? snap.wasNearBottom : this.wasNearBottom) {
        this.prependAnchored = false
        this.prependGuardScrollTop = null
        this.wasNearBottom = true
        this.scrollToBottom(false)
      } else if (this.prependAnchored && this.el.scrollHeight > this.el.clientHeight) {
        this.wasNearBottom = false
      } else {
        this.prependAnchored = false
        this.wasNearBottom = this.isNearBottom()
      }

      this.syncJumpButton()
    },
    destroyed() {
      this.cancelAutoScroll()
      this.el.removeEventListener("scroll", this.onScroll)
      this.el.removeEventListener("scrollend", this.onScrollEnd)
      this.el.removeEventListener("wheel", this.onWheel)
      this.el.removeEventListener("touchstart", this.onUserScrollInterrupt)
      this.el.removeEventListener("pointerdown", this.onUserScrollInterrupt)
      this.el.removeEventListener("click", this.onClick)
      this.el.removeEventListener("load", this.onMediaLoad, true)
      this.jumpBtn?.removeEventListener("click", this.onJumpClick)
      window.removeEventListener("resize", this.onResize)
      window.visualViewport?.removeEventListener("resize", this.onResize)
      this.resizeObserver?.disconnect()
      this.highlightTimers.forEach((timerId) => clearTimeout(timerId))
      this.highlightTimers.clear()
    },
    handleResize() {
      if (this.restoringPrepend) return
      if (this.wasNearBottom) {
        if (
          this.autoScrolling &&
          this.el.scrollHeight === this.autoScrollTargetHeight &&
          this.el.clientHeight === this.autoScrollClientHeight
        ) {
          return
        }
        this.scrollToBottom(true)
      } else {
        this.syncJumpButton()
      }
    },
    cancelAutoScroll() {
      this.autoScrolling = false
      this.autoScrollTargetHeight = null
      this.autoScrollClientHeight = null
      if (this.autoScrollTimer !== null) {
        clearTimeout(this.autoScrollTimer)
        this.autoScrollTimer = null
      }
    },
    armAutoScrollTimeout() {
      if (this.autoScrollTimer !== null) {
        clearTimeout(this.autoScrollTimer)
      }
      this.autoScrollTimer = setTimeout(() => {
        this.autoScrollTimer = null
        if (!this.autoScrolling) return
        this.autoScrolling = false
        this.autoScrollTargetHeight = null
        this.autoScrollClientHeight = null
        this.wasNearBottom = this.isNearBottom()
        this.syncJumpButton()
      }, AUTO_SCROLL_SETTLE_TIMEOUT_MS)
    },
    isNearBottom() {
      const distanceFromBottom =
        this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight
      return distanceFromBottom < NEAR_BOTTOM_THRESHOLD_PX
    },
    syncJumpButton() {
      if (!this.jumpBtn) return
      const hasOverflow = this.el.scrollHeight - this.el.clientHeight > NEAR_BOTTOM_THRESHOLD_PX
      this.jumpBtn.hidden = !hasOverflow || this.wasNearBottom
    },
    jumpToMessage(targetId) {
      const target = document.getElementById(targetId)
      if (!target || !this.el.contains(target)) return

      this.cancelAutoScroll()
      this.wasNearBottom = false
      this.prependGuardScrollTop = null
      this.prependAnchored = false
      target.scrollIntoView({behavior: "smooth", block: "center"})
      target.classList.add(...JUMP_HIGHLIGHT_CLASSES)

      if (this.highlightTimers.has(targetId)) {
        clearTimeout(this.highlightTimers.get(targetId))
      }

      const timerId = setTimeout(() => {
        const current = document.getElementById(targetId)
        if (current) {
          current.classList.remove(...JUMP_HIGHLIGHT_CLASSES)
        }
        this.highlightTimers.delete(targetId)
      }, 1600)

      this.highlightTimers.set(targetId, timerId)
    },
    scrollToBottom(instant) {
      this.prependGuardScrollTop = null
      this.prependAnchored = false
      const maxScrollTop = Math.max(0, this.el.scrollHeight - this.el.clientHeight)

      if (instant || maxScrollTop - this.el.scrollTop <= 1) {
        this.cancelAutoScroll()
        if (typeof this.el.scrollTo === "function") {
          this.el.scrollTo({top: maxScrollTop, behavior: "auto"})
        } else {
          this.el.scrollTop = maxScrollTop
        }
        return
      }

      this.autoScrolling = true
      this.autoScrollLastTop = this.el.scrollTop
      this.autoScrollTargetHeight = this.el.scrollHeight
      this.autoScrollClientHeight = this.el.clientHeight
      this.armAutoScrollTimeout()

      if (typeof this.el.scrollTo === "function") {
        this.el.scrollTo({
          top: maxScrollTop,
          behavior: "smooth"
        })
        if (this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight <= 1) {
          this.cancelAutoScroll()
        }
      } else {
        this.el.scrollTop = maxScrollTop
        this.cancelAutoScroll()
      }
    }
  },
  Composer: {
    mounted() {
      this.mode = this.el.dataset.composerMode || "message"
      this.form = this.el.closest("form")
      this.composing = false
      this.lastResetSeq = this.el.dataset.resetSeq || "0"
      this.lastEditId = this.el.dataset.editId || ""
      this.pendingEditValue = null
      this.popover = this.el.dataset.mentionPopover
        ? document.getElementById(this.el.dataset.mentionPopover)
        : null
      this.candidates = []
      this.lastCandidatesJson = null
      this.filteredCandidates = []
      this.mentionContext = null
      this.lastMentionQuery = null
      this.mentionIndex = 0
      this.mentionOpen = false
      this.dismissedStart = null
      this.pointerEventName =
        typeof window !== "undefined" && typeof window.PointerEvent !== "undefined"
          ? "pointerdown"
          : "mousedown"

      this.syncCandidates()

      this.onCompositionStart = () => {
        this.composing = true
      }
      this.onCompositionEnd = () => {
        this.composing = false
        this.autoResize()
        if (this.mode === "message") {
          this.updateMentions()
        }
      }
      this.onInput = () => {
        this.autoResize()
        if (this.mode === "message") {
          this.updateMentions()
        }
      }
      this.onKeyDown = (event) => this.handleKeyDown(event)
      this.onKeyUp = (event) => {
        if (this.mode !== "message") return
        if (
          event.key === "ArrowDown" ||
          event.key === "ArrowUp" ||
          event.key === "Enter" ||
          event.key === "Tab" ||
          event.key === "Escape"
        ) {
          return
        }
        this.updateMentions()
      }
      this.onClick = () => {
        if (this.mode === "message") {
          this.updateMentions()
        }
      }
      this.onBlur = () => {
        this.dismissedStart = null
        this.closeMentions()
      }
      this.onPaste = (event) => this.handlePaste(event)
      this.onSelectionChange = () => {
        if (this.mode === "message" && document.activeElement === this.el) {
          this.updateMentions()
        }
      }
      this.onPopoverMouseDown = (event) => {
        // Keep focus on the textarea when interacting with popover items or scrollbar.
        event.preventDefault()
      }
      this.onPopoverClick = (event) => {
        if (event.button !== 0) return
        const option = event.target?.closest?.("[data-mention-username]")
        if (!option || !this.popover?.contains(option)) return
        event.preventDefault()
        const username = option.getAttribute("data-mention-username")
        const candidate = this.filteredCandidates.find((item) => item.username === username)
        if (candidate) {
          this.selectMention(candidate)
        }
      }

      this.el.addEventListener("compositionstart", this.onCompositionStart)
      this.el.addEventListener("compositionend", this.onCompositionEnd)
      this.el.addEventListener("input", this.onInput)
      this.el.addEventListener("keydown", this.onKeyDown)
      this.el.addEventListener("keyup", this.onKeyUp)
      this.el.addEventListener("click", this.onClick)
      this.el.addEventListener("blur", this.onBlur)

      if (this.mode === "message") {
        this.el.addEventListener("paste", this.onPaste)
        document.addEventListener("selectionchange", this.onSelectionChange)
      }

      if (this.popover) {
        this.popover.addEventListener("mousedown", this.onPopoverMouseDown)
        this.popover.addEventListener("click", this.onPopoverClick)
      }

      this.autoResize()

      if (this.mode === "edit") {
        this.focusAtEnd()
      }
    },
    beforeUpdate(toEl) {
      this.pendingEditValue = null
      if (this.mode === "edit" && toEl) {
        const nextEditId = toEl.dataset?.editId || ""
        if (nextEditId !== this.lastEditId) {
          this.pendingEditValue =
            typeof toEl.value === "string" ? toEl.value : toEl.textContent || ""
        }
      }
    },
    updated() {
      const candidatesChanged = this.syncCandidates()

      if (this.mode === "message") {
        const seq = this.el.dataset.resetSeq || "0"
        if (seq !== this.lastResetSeq) {
          this.lastResetSeq = seq
          this.el.value = ""
          this.dismissedStart = null
          this.closeMentions()
        } else if (candidatesChanged && this.mentionOpen) {
          this.updateMentions()
        }
        this.syncMentionAria()
      }

      if (this.mode === "edit") {
        const editId = this.el.dataset.editId || ""
        const pendingEditValue = this.pendingEditValue
        this.pendingEditValue = null
        if (editId !== this.lastEditId) {
          this.lastEditId = editId
          if (typeof pendingEditValue === "string") {
            this.el.value = pendingEditValue
          }
          this.focusAtEnd()
        }
      }

      this.autoResize()
    },
    destroyed() {
      this.el.removeEventListener("compositionstart", this.onCompositionStart)
      this.el.removeEventListener("compositionend", this.onCompositionEnd)
      this.el.removeEventListener("input", this.onInput)
      this.el.removeEventListener("keydown", this.onKeyDown)
      this.el.removeEventListener("keyup", this.onKeyUp)
      this.el.removeEventListener("click", this.onClick)
      this.el.removeEventListener("blur", this.onBlur)

      if (this.mode === "message") {
        this.el.removeEventListener("paste", this.onPaste)
        document.removeEventListener("selectionchange", this.onSelectionChange)
      }

      if (this.popover) {
        this.popover.removeEventListener("mousedown", this.onPopoverMouseDown)
        this.popover.removeEventListener("click", this.onPopoverClick)
      }

      this.closeMentions()
    },
    focusAtEnd() {
      this.el.focus()
      const len = this.el.value.length
      if (typeof this.el.setSelectionRange === "function") {
        this.el.setSelectionRange(len, len)
      }
    },
    autoResize() {
      this.el.style.height = "auto"
      const scrollHeight = this.el.scrollHeight
      const nextHeight = Math.min(scrollHeight, COMPOSER_MAX_HEIGHT_PX)
      if (nextHeight > 0) {
        this.el.style.height = `${nextHeight}px`
      }
      this.el.style.overflowY = scrollHeight > COMPOSER_MAX_HEIGHT_PX ? "auto" : "hidden"
    },
    isComposing(event) {
      return Boolean(event.isComposing || this.composing || event.keyCode === 229)
    },
    hasActiveUploads() {
      const input = this.form?.querySelector("input[type='file'][data-phx-upload-ref]")
      return Boolean(input && input.getAttribute("data-phx-active-refs"))
    },
    submitForm() {
      if (!this.form) return
      if (this.el.readOnly || this.form.classList.contains("phx-submit-loading")) return
      if (typeof this.form.requestSubmit === "function") {
        this.form.requestSubmit()
      } else {
        this.form.dispatchEvent(new Event("submit", {bubbles: true, cancelable: true}))
      }
    },
    handleKeyDown(event) {
      if (this.isComposing(event)) return

      if (this.mentionOpen && this.filteredCandidates.length > 0) {
        const result = resolveMentionKeyAction({
          key: event.key,
          shiftKey: event.shiftKey,
          ctrlKey: event.ctrlKey,
          metaKey: event.metaKey,
          altKey: event.altKey,
          mentionIndex: this.mentionIndex,
          filteredCandidates: this.filteredCandidates,
          mentionContext: this.mentionContext
        })

        if (result.action === "move") {
          event.preventDefault()
          this.mentionIndex = result.nextIndex
          this.renderMentions()
          return
        }

        if (result.action === "select") {
          event.preventDefault()
          if (result.candidate) {
            this.selectMention(result.candidate)
          }
          return
        }

        if (result.action === "submit_exact") {
          this.closeMentions()
        }

        if (result.action === "dismiss") {
          event.preventDefault()
          this.dismissedStart = this.mentionContext ? this.mentionContext.start : null
          this.closeMentions()
          return
        }
      }

      if (
        event.key === "Enter" &&
        !event.shiftKey &&
        !event.ctrlKey &&
        !event.metaKey &&
        !event.altKey
      ) {
        if (window.matchMedia?.("(pointer: coarse)")?.matches) {
          return
        }
        event.preventDefault()
        if (this.mode === "edit") {
          this.submitForm()
        } else if (this.el.value.trim() !== "" || this.hasActiveUploads()) {
          this.submitForm()
        }
        return
      }

      if (event.key === "Escape" && this.mode === "edit") {
        event.preventDefault()
        this.pushEvent(this.el.dataset.cancelEvent || "cancel_edit_message", {})
      }
    },
    handlePaste(event) {
      const plainText = event.clipboardData?.getData?.("text/plain") || ""
      if (plainText !== "") return
      const imageFiles = extractClipboardImages(event.clipboardData)
      if (imageFiles.length === 0) return

      event.preventDefault()
      const fileInput = this.form?.querySelector("input[type='file'][data-phx-upload-ref]")
      const uploadName = this.el.dataset.uploadName || fileInput?.name || "images"

      if (typeof this.upload === "function") {
        this.upload(uploadName, imageFiles)
      } else if (fileInput && typeof DataTransfer !== "undefined") {
        const dt = new DataTransfer()
        imageFiles.forEach((file) => dt.items.add(file))
        fileInput.files = dt.files
        fileInput.dispatchEvent(new Event("input", {bubbles: true}))
      }
    },
    syncCandidates() {
      const raw = this.el.dataset.mentionCandidates || "[]"
      if (raw === this.lastCandidatesJson) return false
      this.lastCandidatesJson = raw
      this.candidates = parseMentionCandidates(raw)
      return true
    },
    updateMentions() {
      if (!this.popover || this.mode !== "message") return

      const ctx = findMentionContext(this.el.value, this.el.selectionStart, this.el.selectionEnd)
      if (!ctx) {
        this.dismissedStart = null
        this.closeMentions()
        return
      }

      if (this.dismissedStart !== null && ctx.start === this.dismissedStart) {
        this.closeMentions()
        return
      }

      if (this.dismissedStart !== null && ctx.start !== this.dismissedStart) {
        this.dismissedStart = null
      }

      const prevSelected =
        this.mentionOpen && this.filteredCandidates[this.mentionIndex]
          ? this.filteredCandidates[this.mentionIndex].username
          : null

      const filtered = filterMentionCandidates(this.candidates, ctx.query)
      if (filtered.length === 0) {
        this.closeMentions()
        return
      }

      const nextIndex = resolveMentionIndex({
        mentionOpen: this.mentionOpen,
        lastMentionQuery: this.lastMentionQuery,
        currentQuery: ctx.query,
        prevSelected,
        filtered
      })

      this.mentionContext = ctx
      this.lastMentionQuery = ctx.query
      this.filteredCandidates = filtered
      this.mentionIndex = nextIndex
      this.mentionOpen = true
      this.renderMentions()
    },
    renderMentions() {
      if (!this.popover) return

      this.popover.replaceChildren()

      this.filteredCandidates.forEach((candidate, idx) => {
        const isActive = idx === this.mentionIndex
        const btn = document.createElement("button")
        btn.type = "button"
        btn.id = `mention-option-${idx}`
        btn.setAttribute("role", "option")
        btn.setAttribute("aria-selected", isActive ? "true" : "false")
        btn.setAttribute("data-role", "mention-option")
        btn.setAttribute("data-mention-username", candidate.username)
        btn.className = isActive ? MENTION_OPTION_ACTIVE_CLASS : MENTION_OPTION_IDLE_CLASS

        const left = document.createElement("span")
        left.className = "flex items-center gap-2 min-w-0 flex-1"

        const dot = document.createElement("span")
        dot.className = candidate.online
          ? "size-2 rounded-full bg-emerald-400 shrink-0"
          : "size-2 rounded-full bg-zinc-600 shrink-0"
        left.appendChild(dot)

        const primary = document.createElement("span")
        primary.className = "font-semibold truncate"
        primary.textContent = candidate.display_name || candidate.username
        left.appendChild(primary)

        const handle = document.createElement("span")
        handle.className = "text-zinc-400 font-mono truncate"
        handle.textContent = `@${candidate.username}`
        left.appendChild(handle)

        btn.appendChild(left)

        if (typeof candidate.status === "string" && candidate.status !== "") {
          const status = document.createElement("span")
          status.className = "hidden sm:inline truncate max-w-44 text-[11px] text-zinc-400 shrink-0"
          status.textContent = candidate.status
          btn.appendChild(status)
        }

        this.popover.appendChild(btn)
      })

      this.popover.hidden = false
      this.syncMentionAria()

      const activeEl = document.getElementById(`mention-option-${this.mentionIndex}`)
      activeEl?.scrollIntoView?.({block: "nearest"})
    },
    syncMentionAria() {
      if (this.mode !== "message") return
      if (this.mentionOpen && this.filteredCandidates.length > 0) {
        this.el.setAttribute("aria-expanded", "true")
        this.el.setAttribute("aria-activedescendant", `mention-option-${this.mentionIndex}`)
      } else {
        this.el.setAttribute("aria-expanded", "false")
        this.el.removeAttribute("aria-activedescendant")
      }
    },
    closeMentions() {
      this.mentionOpen = false
      this.mentionContext = null
      this.lastMentionQuery = null
      this.filteredCandidates = []
      this.mentionIndex = 0

      if (this.popover) {
        this.popover.hidden = true
        this.popover.replaceChildren()
      }

      this.syncMentionAria()
    },
    selectMention(candidate) {
      if (!candidate || !this.mentionContext) return

      const {value: nextValue, caretPos: nextPos} = applyMentionSelection(
        this.el.value,
        this.mentionContext,
        candidate
      )

      this.el.value = nextValue
      this.dismissedStart = null
      this.closeMentions()
      this.el.focus()
      if (typeof this.el.setSelectionRange === "function") {
        this.el.setSelectionRange(nextPos, nextPos)
      }
      this.autoResize()
      this.el.dispatchEvent(new Event("input", {bubbles: true}))
    }
  },
  GlobalShortcuts: {
    mounted() {
      this.onKeyDown = (event) => {
        if (
          event.defaultPrevented ||
          event.isComposing ||
          event.keyCode === 229 ||
          !event.key
        ) {
          return
        }

        if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
          event.preventDefault()
          this.pushEvent("open_modal", {modal: "search"})
        } else if (event.key === "Escape") {
          this.pushEvent("close_overlays", {})
        }
      }
      window.addEventListener("keydown", this.onKeyDown)
    },
    destroyed() {
      window.removeEventListener("keydown", this.onKeyDown)
    }
  },
  TabVisibility: {
    mounted() {
      this.lastVisible = null
      this.onVisibilityChange = () => this.reportVisibility(false)
      document.addEventListener("visibilitychange", this.onVisibilityChange)
      this.reportVisibility(true)
    },
    reconnected() {
      this.reportVisibility(true)
    },
    destroyed() {
      document.removeEventListener("visibilitychange", this.onVisibilityChange)
    },
    reportVisibility(force) {
      const visible = document.visibilityState === "visible"
      if (!force && this.lastVisible === visible) return
      this.lastVisible = visible
      this.pushEvent("tab_visibility", {visible})
    }
  },
  BrowserNotifications: {
    mounted() {
      this.isDestroyed = false
      this.enabled =
        hasNotificationAPI() &&
        readNotifyPref() &&
        window.Notification.permission === "granted"

      this.onClick = () => this.handleToggleClick()
      this.onStorage = (event) => {
        if (event.key !== null && event.key !== NOTIFY_STORAGE_KEY) return
        this.enabled =
          hasNotificationAPI() &&
          readNotifyPref() &&
          window.Notification.permission === "granted"
        this.syncUI()
      }

      this.el.addEventListener("click", this.onClick)
      window.addEventListener("storage", this.onStorage)
      this.handleEvent("browser_notify", (payload) => this.notify(payload))
      this.syncUI()
    },
    updated() {
      this.syncUI()
    },
    destroyed() {
      this.isDestroyed = true
      this.el.removeEventListener("click", this.onClick)
      window.removeEventListener("storage", this.onStorage)
    },
    async handleToggleClick() {
      if (this.toggling) return
      if (!hasNotificationAPI()) {
        this.syncUI()
        return
      }

      if (this.enabled) {
        this.enabled = false
        writeNotifyPref(false)
        this.syncUI()
        return
      }

      if (window.Notification.permission === "granted") {
        this.enabled = true
        writeNotifyPref(true)
        this.syncUI()
        return
      }

      if (window.Notification.permission === "denied") {
        this.enabled = false
        writeNotifyPref(false)
        this.syncUI()
        return
      }

      this.toggling = true
      try {
        const permission = await window.Notification.requestPermission()
        if (this.isDestroyed) return
        this.enabled = permission === "granted"
        writeNotifyPref(this.enabled)
        this.syncUI()
      } catch (_err) {
        if (this.isDestroyed) return
        this.enabled = false
        writeNotifyPref(false)
        this.syncUI()
      } finally {
        this.toggling = false
      }
    },
    syncUI() {
      const label = this.el.querySelector("[data-notify-label]")
      const activeClasses = [
        "border-indigo-500/60",
        "bg-indigo-600/20",
        "text-indigo-200"
      ]
      const blockedClasses = [
        "border-rose-500/40",
        "bg-rose-950/40",
        "text-rose-300"
      ]
      const idleClasses = ["border-zinc-700/80", "bg-zinc-900", "text-zinc-400"]

      this.el.classList.remove(...activeClasses, ...blockedClasses, ...idleClasses)

      if (!hasNotificationAPI()) {
        this.el.disabled = true
        this.el.setAttribute("aria-pressed", "false")
        this.el.setAttribute("aria-label", "Browser notifications unavailable")
        this.el.setAttribute("title", "Browser notifications are not supported in this browser")
        this.el.dataset.notifyState = "unsupported"
        this.el.classList.add(...idleClasses)
        if (label) label.textContent = "Alerts"
        return
      }

      this.el.disabled = false
      const permission = window.Notification.permission

      if (permission === "denied") {
        this.enabled = false
        this.el.setAttribute("aria-pressed", "false")
        this.el.setAttribute("aria-label", "Browser notifications blocked")
        this.el.setAttribute("title", "Notifications blocked in browser settings")
        this.el.dataset.notifyState = "blocked"
        this.el.classList.add(...blockedClasses)
        if (label) label.textContent = "Blocked"
        return
      }

      if (this.enabled && permission === "granted") {
        this.el.setAttribute("aria-pressed", "true")
        this.el.setAttribute("aria-label", "Disable browser notifications")
        this.el.setAttribute("title", "Browser notifications enabled (click to mute)")
        this.el.dataset.notifyState = "on"
        this.el.classList.add(...activeClasses)
        if (label) label.textContent = "Alerts on"
        return
      }

      this.el.setAttribute("aria-pressed", "false")
      this.el.setAttribute("aria-label", "Enable browser notifications")
      this.el.setAttribute("title", "Enable browser notifications for mentions, replies, and DMs")
      this.el.dataset.notifyState = "off"
      this.el.classList.add(...idleClasses)
      if (label) label.textContent = "Alerts"
    },
    notify(payload) {
      if (!payload || typeof payload !== "object") return
      if (!hasNotificationAPI() || !this.enabled) return
      if (window.Notification.permission !== "granted") {
        this.enabled = false
        writeNotifyPref(false)
        this.syncUI()
        return
      }

      const title = formatNotificationTitle(payload)
      const body = typeof payload.body_preview === "string" ? payload.body_preview : ""
      const tag = payload.message_id
        ? `freechat-msg-${payload.message_id}`
        : `freechat-room-${payload.room_id || "notify"}`

      try {
        const notification = new window.Notification(title, {body, tag})
        notification.onclick = () => {
          window.focus()
          notification.close()
          if (
            !this.isDestroyed &&
            typeof payload.room_id === "string" &&
            payload.room_id !== ""
          ) {
            this.pushEvent("jump_to_room", {room_id: payload.room_id})
          }
        }
      } catch (_err) {
        // Guard browsers (e.g. Android Chrome) where Notification constructor requires a ServiceWorker.
        this.enabled = false
        writeNotifyPref(false)
        this.syncUI()
      }
    }
  }
}

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  ?.getAttribute("content")

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: () => ({
    _csrf_token: csrfToken,
    tab_visible: document.visibilityState === "visible"
  }),
  hooks: Hooks
})

liveSocket.connect()
window.liveSocket = liveSocket
