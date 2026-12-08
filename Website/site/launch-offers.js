async function refreshLaunchOffers() {
  let offers;
  try {
    const response = await fetch("/api/billing/offers", { cache: "no-store" });
    if (response.ok) offers = (await response.json()).offers;
  } catch {
    // Checkout can still confirm the buyer's price if counts are unavailable.
  }

  for (const card of document.querySelectorAll("[data-plan]")) {
    const remaining = offers?.[card.dataset.plan]?.remaining;
    const known = Number.isInteger(remaining) && remaining >= 0 && remaining <= 100;
    const available = known && remaining > 0;
    card.querySelector(".launch-price").hidden = !available;
    card.querySelector(".standard-price").hidden = available;
    const status = card.querySelector(".plan-availability");
    status.textContent = available
      ? remaining + (remaining === 1 ? " launch discount available" : " launch discounts available")
      : "Launch discount currently unavailable";
    status.hidden = !known;
  }
}

window.addEventListener("pageshow", refreshLaunchOffers);
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refreshLaunchOffers();
});
