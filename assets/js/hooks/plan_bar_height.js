// On the plan bar of the metrics access page. The plan bar scrolls with the
// page; once it is gone above the window, `data-plan-bar-gone` on <html> shows
// the slim sticky bar (#compact-bar) in its place. The flag lives on the root,
// outside what LiveView patches, so a server update never resets it.
//
// The slim bar's height is published as `--plan-bar-h`, so the sticky table
// header sits directly under it; it is measured on every resize.
export const PlanBarHeight = {
  mounted() {
    this.publish = () => {
      const bar = document.getElementById("compact-bar")
      const height = bar ? Math.ceil(bar.getBoundingClientRect().height) : 0
      document.documentElement.style.setProperty("--plan-bar-h", `${height}px`)
    }

    // Below md the plan options scroll sideways in one row: bring the selected
    // one into view, without scrolling the page.
    this.revealSelected = () => {
      const selected = this.el.querySelector("#plan-picker [aria-current=true]")
      const row = selected && selected.parentElement
      if (!row || row.scrollWidth <= row.clientWidth) return
      const left = selected.offsetLeft - row.offsetLeft
      row.scrollLeft = left - (row.clientWidth - selected.offsetWidth) / 2
    }

    // Gone: no longer on screen, and above it (not below, as on a short window
    // scrolled to the top).
    this.visibility = new IntersectionObserver(([entry]) => {
      const gone = !entry.isIntersecting && entry.boundingClientRect.bottom <= 0
      document.documentElement.toggleAttribute("data-plan-bar-gone", gone)
    })
    this.visibility.observe(this.el)

    this.resize = new ResizeObserver(this.publish)
    this.observeBar()
    this.publish()
    this.revealSelected()
  },

  // The slim bar is re-rendered with the page; watch the element on screen.
  observeBar() {
    const bar = document.getElementById("compact-bar")
    if (bar && bar !== this.bar) {
      if (this.bar) this.resize.unobserve(this.bar)
      this.resize.observe(bar)
      this.bar = bar
    }
  },

  updated() {
    this.observeBar()
    this.publish()
    this.revealSelected()
  },

  destroyed() {
    if (this.visibility) this.visibility.disconnect()
    if (this.resize) this.resize.disconnect()
    this.visibility = null
    this.resize = null
    this.bar = null
    document.documentElement.removeAttribute("data-plan-bar-gone")
    document.documentElement.style.removeProperty("--plan-bar-h")
  },
}
