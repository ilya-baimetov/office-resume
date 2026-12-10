let offerRequest;
let lastOfferRequestAt = -Infinity;

function parseRemaining(offers, plan) {
  const remaining = offers?.[plan]?.remaining;
  const known = Number.isInteger(remaining) && remaining >= 0 && remaining <= 100;
  return { remaining, known, available: known && remaining > 0 };
}

function refreshLaunchOffers() {
  if (offerRequest || Date.now() - lastOfferRequestAt < 30_000) return offerRequest;
  lastOfferRequestAt = Date.now();
  offerRequest = loadLaunchOffers().finally(() => { offerRequest = undefined; });
  return offerRequest;
}

async function loadLaunchOffers() {
  const cards = document.querySelectorAll("[data-plan]");
  if (!cards.length) return;

  let offers;
  try {
    const response = await fetch("/api/billing/offers");
    if (response.ok) offers = (await response.json()).offers;
  } catch {
    // Checkout can still confirm the buyer's price if counts are unavailable.
  }

  for (const card of cards) {
    const { remaining, known, available } = parseRemaining(offers, card.dataset.plan);
    const launchEl = card.querySelector(".launch-price");
    const standardEl = card.querySelector(".standard-price");
    const status = card.querySelector(".plan-availability");

    if (launchEl) launchEl.hidden = !available;
    if (standardEl) standardEl.hidden = available;

    if (status) {
      status.classList.toggle("is-available", available);
      status.classList.toggle("is-soldout", known && !available);
      if (available) {
        status.textContent = `${remaining} of 100 launch discounts left`;
      } else if (known) {
        status.textContent = "Launch discount sold out";
      } else {
        status.textContent = "100 launch discounts · check in app";
      }
      status.hidden = false;
    }
  }

  const monthly = parseRemaining(offers, "monthly");
  const annual = parseRemaining(offers, "yearly");
  const lifetime = parseRemaining(offers, "lifetime");
  const anyLaunch = monthly.available || annual.available || lifetime.available;

  const annualBadge = document.querySelector("[data-annual-badge]");
  if (annualBadge) {
    const bothRegular = annual.known && annual.remaining === 0 && monthly.known && monthly.remaining === 0;
    annualBadge.hidden = !annual.available && !bothRegular;
    annualBadge.textContent = annual.available ? "50% off yr 1" : "Save 44%";
  }

  const pricingEyebrow = document.querySelector("[data-pricing-eyebrow]");
  if (pricingEyebrow) {
    pricingEyebrow.textContent = anyLaunch ? "§04 / Launch pricing" : "§04 / Pricing";
  }

  const heroCTA = document.querySelector("[data-hero-pricing-cta]");
  if (heroCTA) {
    if (monthly.available) {
      heroCTA.textContent = "See launch pricing (from $0.99/mo)";
    } else if (annual.available) {
      heroCTA.textContent = "See launch pricing (from $9.99/yr)";
    } else if (lifetime.available) {
      heroCTA.textContent = "See launch pricing (from $19.99)";
    } else {
      heroCTA.textContent = "See pricing ($19.99/year)";
    }
  }
}

function setupStageTabs() {
  const showcase = document.querySelector(".desktop-showcase");
  if (!showcase) return;
  const tabs = [...showcase.querySelectorAll('.stage-switcher [role="tab"]')];
  const panel = showcase.querySelector("#desktop-stage-panel");
  const caption = showcase.querySelector("[data-stage-caption]");
  const badges = [...showcase.querySelectorAll("[data-win-state]")];
  if (!tabs.length) return;

  const captions = {
    working: "Active desk · Watching 4 open Office windows locally",
    without: "Normal Mac restart · 0 documents or drafts restored",
    restored: "Restored · 4 windows & positions recovered",
  };

  function activate(tab, moveFocus = false) {
    const mode = tab.dataset.mode || "restored";
    showcase.dataset.stageMode = mode;
    for (const candidate of tabs) {
      const selected = candidate === tab;
      candidate.setAttribute("aria-selected", String(selected));
      candidate.tabIndex = selected ? 0 : -1;
    }
    if (panel && tab.id) panel.setAttribute("aria-labelledby", tab.id);
    if (caption && captions[mode]) caption.textContent = captions[mode];
    for (const badge of badges) {
      const kind = badge.dataset.winState;
      if (mode === "working") {
        badge.textContent = kind === "draft" ? "Drafting" : "Open";
      } else if (mode === "without") {
        badge.textContent = "Closed";
      } else {
        badge.textContent = kind === "draft" ? "Reopened" : "Restored";
      }
    }
    if (moveFocus) tab.focus();
  }

  for (const tab of tabs) {
    tab.addEventListener("click", () => activate(tab, false));
    tab.addEventListener("keydown", (event) => {
      const idx = tabs.indexOf(tab);
      let next = null;
      if (event.key === "ArrowRight") next = tabs[(idx + 1) % tabs.length];
      else if (event.key === "ArrowLeft") next = tabs[(idx - 1 + tabs.length) % tabs.length];
      else if (event.key === "Home") next = tabs[0];
      else if (event.key === "End") next = tabs[tabs.length - 1];
      if (next) {
        event.preventDefault();
        activate(next, true);
      }
    });
  }
}

function setupMobileMenu() {
  const menu = document.querySelector(".nav-mobile");
  if (!menu) return;

  menu.querySelectorAll(".nav-mobile-panel a").forEach((link) => {
    link.addEventListener("click", () => {
      menu.open = false;
    });
  });

  document.addEventListener("click", (event) => {
    if (menu.open && !menu.contains(event.target)) {
      menu.open = false;
    }
  });

  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && menu.open) {
      menu.open = false;
      menu.querySelector("summary")?.focus();
    }
  });
}

setupStageTabs();
setupMobileMenu();
window.addEventListener("pageshow", refreshLaunchOffers);
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refreshLaunchOffers();
});
