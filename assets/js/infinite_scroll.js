export const InfiniteScroll = {
  mounted() {
    this.observer = new IntersectionObserver(entries => {
      const entry = entries[0];
      if (entry.isIntersecting) {
        this.pushEvent('load_more');
      }
    }, {
      rootMargin: '200px',
    });

    this.observer.observe(this.el);
  },
  destroyed() {
    this.observer && this.observer.disconnect();
  }
}; 