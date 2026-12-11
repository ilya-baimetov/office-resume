(() => {
  const root = document.documentElement;
  const storageKey = "office-site-theme";
  let theme = "light";
  try {
    if (localStorage.getItem(storageKey) === "dark") theme = "dark";
  } catch {}
  root.dataset.theme = theme;

  document.addEventListener("DOMContentLoaded", () => {
    const toggle = document.querySelector(".theme-toggle");
    if (!toggle) return;

    function updateLabel() {
      const label = root.dataset.theme === "dark" ? "Switch to day mode" : "Switch to night mode";
      toggle.setAttribute("aria-label", label);
      toggle.title = label;
    }

    toggle.addEventListener("click", () => {
      theme = root.dataset.theme === "dark" ? "light" : "dark";
      root.dataset.theme = theme;
      updateLabel();
      try {
        localStorage.setItem(storageKey, theme);
      } catch {}
    });

    updateLabel();
    toggle.hidden = false;
  }, { once: true });
})();
