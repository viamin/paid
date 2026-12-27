import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["source", "status"]

  // @spec SUBSCRIPTION-RUNNER-AUTH-012
  async copy() {
    try {
      await window.navigator.clipboard.writeText(this.sourceTarget.textContent.trim())
      this.statusTarget.textContent = "URL copied."
    } catch {
      this.statusTarget.textContent = "Copy unavailable. Open the sign-in link or copy the URL below."
    }
  }
}
