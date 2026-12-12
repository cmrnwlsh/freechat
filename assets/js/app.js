import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"

const Hooks = {
  ChatScroll: {
    mounted() {
      this.scrollToBottom(true)
    },
    updated() {
      const distanceFromBottom =
        this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight
      if (distanceFromBottom < 180) {
        this.scrollToBottom(false)
      }
    },
    scrollToBottom(instant) {
      this.el.scrollTo({
        top: this.el.scrollHeight,
        behavior: instant ? "auto" : "smooth"
      })
    }
  },
  GlobalShortcuts: {
    mounted() {
      this.onKeyDown = (event) => {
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
  }
}

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  ?.getAttribute("content")

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: {_csrf_token: csrfToken},
  hooks: Hooks
})

liveSocket.connect()
window.liveSocket = liveSocket
