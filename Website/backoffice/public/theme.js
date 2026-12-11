(() => {
  let saved;
  try { saved = localStorage.getItem("office-panel-theme"); } catch {}
  const dark = saved === "dark" || (saved !== "light" && matchMedia("(prefers-color-scheme: dark)").matches);
  document.documentElement.classList.toggle("dark", dark);
})();
