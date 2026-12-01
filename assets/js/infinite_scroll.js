export const InfiniteScroll = {
  mounted() {
    this.observer = new IntersectionObserver(entries => {
      // Several entries can be delivered at once; the last one is the current state
      const entry = entries[entries.length - 1];
      if (entry.isIntersecting) {
        // The push is rejected while the LiveView is disconnected - the observer is
        // re-armed in reconnected(), so nothing is lost
        this.pushEvent('load_more').catch(() => {});
      }
    }, {
      rootMargin: '200px',
    });

    this.observer.observe(this.el);
  },
  reconnected() {
    // The observer fires only when the element enters or leaves the viewport. If it
    // stayed in view while disconnected, observe it again to get a fresh first callback.
    if (this.observer) {
      this.observer.unobserve(this.el);
      this.observer.observe(this.el);
    }
  },
  destroyed() {
    this.observer && this.observer.disconnect();
  }
};
