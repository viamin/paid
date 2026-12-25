import { Controller } from "@hotwired/stimulus"
import { Turbo } from "@hotwired/turbo-rails"

export default class extends Controller {
  static values = { url: String }

  connect() {
    this.scheduleRefresh()
  }

  disconnect() {
    window.clearTimeout(this.timer)
  }

  // @spec SUBSCRIPTION-RUNNER-AUTH-014
  scheduleRefresh() {
    this.timer = window.setTimeout(() => {
      if (!this.element.isConnected) return
      if (document.hidden) {
        this.scheduleRefresh()
        return
      }
      Turbo.visit(this.urlValue, { action: "replace" })
    }, 2000)
  }
}
