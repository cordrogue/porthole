// Merges the showcase's separate windows into one desktop as the page scrolls.
// Sets --desk, --files and --term (0 = spatial, 1 = merged); CSS owns the transforms.
(() => {
  const showcase = document.querySelector(".showcase");
  const pin = showcase?.querySelector(".pin");
  if (!pin) return;

  const buttons = [...showcase.querySelectorAll(".mode [data-layout]")];
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");

  // Each layer's share of the timeline: the desktop leads and the windows land on it.
  const layers = [
    ["--desk", 0, 0.72],
    ["--files", 0.12, 0.86],
    ["--term", 0.26, 1],
  ];
  const MERGE_END = 0.86; // The rest of the pinned scroll holds the merged desktop.
  const FULL_DURATION = 750;

  let stickyTop = 0;
  let travel = 0;
  let scrollDriven = false;
  let scrolled = 0; // Where the page's scroll position is on the timeline.
  let shown = 0; // What is on screen. Differs from `scrolled` after a button press.
  let frame = 0;
  let selected = "";

  const clamp = (n) => Math.min(1, Math.max(0, n));
  const ease = (n) => n * n * (3 - 2 * n);
  const readScroll = () =>
    clamp((stickyTop - showcase.getBoundingClientRect().top) / (travel * MERGE_END));

  function select(layout) {
    if (layout === selected) return;
    selected = layout;
    for (const button of buttons) {
      button.setAttribute("aria-pressed", String(button.dataset.layout === layout));
    }
  }

  function render() {
    for (const [name, start, end] of layers) {
      const value = ease(clamp((shown - start) / (end - start)));
      showcase.style.setProperty(name, value.toFixed(4));
    }
    // A running button animation has already announced its destination.
    if (!frame) select(shown < 0.5 ? "spatial" : "desktop");
  }

  function onScroll() {
    if (!scrollDriven) return;
    const previous = scrolled;
    scrolled = readScroll();
    if (frame || scrolled === previous) return;

    // Cover the remaining distance in proportion to the remaining scroll. This follows
    // the scroll exactly by default, and after a button press rejoins it without a jump.
    shown = scrolled > previous
      ? 1 - (1 - shown) * ((1 - scrolled) / (1 - previous))
      : shown * (scrolled / previous);
    render();
  }

  function measure() {
    const following = scrollDriven && !frame && Math.abs(shown - scrolled) < 0.001;
    const style = getComputedStyle(pin);
    stickyTop = parseFloat(style.top) || 0;
    travel = showcase.getBoundingClientRect().height - pin.getBoundingClientRect().height;
    scrollDriven = !reducedMotion.matches && style.position === "sticky" && travel > 1;
    if (!scrollDriven) return;

    scrolled = readScroll();
    if (following && shown !== scrolled) {
      shown = scrolled;
      render();
    }
  }

  function show(layout) {
    cancelAnimationFrame(frame);
    frame = 0;
    select(layout);

    const from = shown;
    const to = layout === "desktop" ? 1 : 0;
    const duration = FULL_DURATION * Math.abs(to - from);
    if (reducedMotion.matches || !duration) {
      shown = to;
      render();
      return;
    }

    let began;
    const step = (now) => {
      began ??= now;
      const progress = clamp((now - began) / duration);
      shown = progress === 1 ? to : from + (to - from) * progress;
      frame = progress < 1 ? requestAnimationFrame(step) : 0;
      render();
    };
    frame = requestAnimationFrame(step);
  }

  for (const button of buttons) {
    button.addEventListener("click", () => show(button.dataset.layout));
  }

  reducedMotion.addEventListener("change", () => {
    if (reducedMotion.matches) show(selected); // Settle on the nearer layout.
    measure();
  });

  showcase.classList.add("motion-ready");
  measure();
  if (scrollDriven) shown = scrolled;
  render();

  addEventListener("scroll", onScroll, { passive: true });
  addEventListener("resize", measure);
  const observer = new ResizeObserver(measure);
  observer.observe(showcase);
  observer.observe(pin);
})();
