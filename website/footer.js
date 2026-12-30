// The footer: a soft light follows the pointer across the name, on a requestAnimationFrame loop that
// runs only while the footer shows and the pointer moves; on touch screens or with reduced motion it
// rests in the middle. The same footer as the ClamVault and ClamNotes websites.
(() => {
  const footer = document.querySelector("footer.footer");
  const mark = footer && footer.querySelector(".footer-mark");
  if (!mark || !("IntersectionObserver" in window)) return;
  const root = document.documentElement;
  const reduce = matchMedia("(prefers-reduced-motion: reduce)");

  new IntersectionObserver((entries) => {
    root.classList.toggle("at-footer", entries[entries.length - 1].isIntersecting);
  }).observe(footer);

  let on = false, running = false, seen = false, last = 0, tau = 0.55;
  let px = 50, py = 45, tx = 50, ty = 45;

  const frame = (t) => {
    if (!on || document.hidden) { running = false; return; }
    const dt = last ? Math.min(0.05, (t - last) / 1000) : 0;
    last = t;
    const k = 1 - Math.exp(-dt / tau);
    px += (tx - px) * k;
    py += (ty - py) * k;
    mark.style.setProperty("--lx", `${px.toFixed(2)}%`);
    mark.style.setProperty("--ly", `${py.toFixed(2)}%`);
    // Settled: stop until the pointer moves again.
    if (Math.abs(tx - px) + Math.abs(ty - py) < 0.05) { running = false; return; }
    requestAnimationFrame(frame);
  };
  const run = () => {
    if (running || !on || document.hidden || reduce.matches) return;
    running = true;
    last = 0;
    requestAnimationFrame(frame);
  };

  addEventListener("pointermove", (e) => {
    if (e.pointerType === "touch" || !on) return;
    const r = mark.getBoundingClientRect();
    tx = Math.min(110, Math.max(-10, ((e.clientX - r.left) / r.width) * 100));
    ty = Math.min(120, Math.max(-20, ((e.clientY - r.top) / r.height) * 100));
    tau = 0.55;
    run();
  }, { passive: true });

  new IntersectionObserver((entries) => {
    on = entries[entries.length - 1].isIntersecting;
    // First seen on a screen without a pointer: the light glides in from the left to the middle.
    if (on && !seen) {
      seen = true;
      if (!reduce.matches && matchMedia("(hover: none)").matches) { px = -15; tau = 0.9; }
    }
    run();
  }).observe(mark);
  document.addEventListener("visibilitychange", run);
})();
