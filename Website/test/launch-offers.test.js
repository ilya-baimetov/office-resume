import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = readFileSync(new URL("../site/index.html", import.meta.url), "utf8");
const script = readFileSync(new URL("../site/launch-offers.js", import.meta.url), "utf8");

function createHarness(fetchImpl, elements = {}) {
  const annualBadge = { textContent: "Save 44%", hidden: true };
  const pricingEyebrow = { textContent: "§04 / Pricing" };
  const heroCTA = { textContent: "See pricing — $19.99/year" };
  const cards = ["monthly", "yearly", "lifetime"].map((plan) => {
    const launch = { hidden: true };
    const standard = { hidden: false };
    const status = {
      hidden: false,
      textContent: "100 launch discounts · check in app",
      classes: new Set(),
      classList: {
        toggle(name, force) {
          if (force) status.classes.add(name);
          else status.classes.delete(name);
        },
      },
    };
    return {
      dataset: { plan },
      launch,
      standard,
      status,
      querySelector(selector) {
        if (selector === ".launch-price") return launch;
        if (selector === ".standard-price") return standard;
        if (selector === ".plan-availability") return status;
        return null;
      },
    };
  });

  const windowListeners = new Map();
  const docListeners = new Map();
  const document = {
    hidden: false,
    querySelectorAll(selector) {
      return selector === "[data-plan]" ? cards : [];
    },
    querySelector(selector) {
      if (selector === "[data-annual-badge]") return annualBadge;
      if (selector === "[data-pricing-eyebrow]") return pricingEyebrow;
      if (selector === "[data-hero-pricing-cta]") return heroCTA;
      return elements[selector] || null;
    },
    addEventListener(event, fn) {
      docListeners.set(event, fn);
    },
  };
  const window = {
    addEventListener(event, fn) {
      windowListeners.set(event, fn);
    },
  };

  vm.runInNewContext(script, { document, window, fetch: fetchImpl });

  return {
    cards: Object.fromEntries(cards.map((c) => [c.dataset.plan, c])),
    annualBadge,
    pricingEyebrow,
    heroCTA,
    documentKeydown: (key) => docListeners.get("keydown")({ key }),
    triggerPageshow: async () => {
      await windowListeners.get("pageshow")();
    },
    triggerVisibility: async () => {
      docListeners.get("visibilitychange")();
      await new Promise((resolve) => setImmediate(resolve));
    },
  };
}

test("index.html defaults fail closed and launch-offers.js wires all dynamic hooks", async () => {
  assert.match(html, /data-hero-pricing-cta>See pricing — \$19\.99\/year</);
  assert.match(html, /data-pricing-eyebrow>§04 \/ Pricing</);
  assert.match(html, /data-annual-badge hidden>Save 44%</);

  let mode = "all";
  const h = createHarness(async () => {
    if (mode === "all") {
      return Response.json({ offers: { monthly: { remaining: 5 }, yearly: { remaining: 1 }, lifetime: { remaining: 100 } } });
    }
    if (mode === "no-monthly") {
      return Response.json({ offers: { monthly: { remaining: 0 }, yearly: { remaining: 3 }, lifetime: { remaining: 10 } } });
    }
    if (mode === "lifetime-only") {
      return Response.json({ offers: { monthly: { remaining: 0 }, yearly: { remaining: 0 }, lifetime: { remaining: 4 } } });
    }
    if (mode === "sold-out") {
      return Response.json({ offers: { monthly: { remaining: 0 }, yearly: { remaining: 0 }, lifetime: { remaining: 0 } } });
    }
    throw new Error("offline");
  });

  // 1. All plans available
  await h.triggerPageshow();
  assert.equal(h.annualBadge.hidden, false);
  assert.equal(h.annualBadge.textContent, "50% off yr 1");
  assert.equal(h.pricingEyebrow.textContent, "§04 / Launch Pricing");
  assert.equal(h.heroCTA.textContent, "See launch pricing — from $0.99/mo");
  assert.equal(h.cards.monthly.launch.hidden, false);
  assert.equal(h.cards.yearly.status.textContent, "1 of 100 launch discounts left");
  assert.equal(h.cards.lifetime.status.textContent, "100 of 100 launch discounts left");

  // 2. Monthly sold out, Annual & Lifetime available
  mode = "no-monthly";
  await h.triggerVisibility();
  assert.equal(h.annualBadge.hidden, false);
  assert.equal(h.annualBadge.textContent, "50% off yr 1");
  assert.equal(h.pricingEyebrow.textContent, "§04 / Launch Pricing");
  assert.equal(h.heroCTA.textContent, "See launch pricing — from $9.99/yr");
  assert.equal(h.cards.monthly.launch.hidden, true);
  assert.equal(h.cards.monthly.status.textContent, "Launch discount sold out");

  // 3. Only Lifetime available
  mode = "lifetime-only";
  await h.triggerVisibility();
  assert.equal(h.annualBadge.textContent, "Save 44%");
  assert.equal(h.pricingEyebrow.textContent, "§04 / Launch Pricing");
  assert.equal(h.heroCTA.textContent, "See launch pricing — from $19.99");

  assert.equal(h.annualBadge.hidden, false);

  // 4. All sold out
  mode = "sold-out";
  await h.triggerVisibility();
  assert.equal(h.annualBadge.textContent, "Save 44%");
  assert.equal(h.pricingEyebrow.textContent, "§04 / Pricing");
  assert.equal(h.heroCTA.textContent, "See pricing — $19.99/year");

  // 5. Re-enable launch offers, then fail refresh: badge, eyebrow, and CTA must reset cleanly
  mode = "all";
  await h.triggerVisibility();
  assert.equal(h.annualBadge.hidden, false);
  assert.equal(h.annualBadge.textContent, "50% off yr 1");
  mode = "error";
  await h.triggerVisibility();
  assert.equal(h.annualBadge.hidden, true);
  assert.equal(h.pricingEyebrow.textContent, "§04 / Pricing");
  assert.equal(h.heroCTA.textContent, "See pricing — $19.99/year");
  assert.equal(h.cards.yearly.launch.hidden, true);
  assert.equal(h.cards.yearly.standard.hidden, false);
});

test("refreshLaunchOffers ignores stale out-of-order responses", async () => {
  const resolvers = [];
  const h = createHarness(() => new Promise((resolve) => {
    resolvers.push(resolve);
  }));

  const first = h.triggerPageshow();
  const second = h.triggerVisibility();
  assert.equal(resolvers.length, 2);

  // Newer request finishes first with sold-out offers
  resolvers[1](Response.json({ offers: { monthly: { remaining: 0 }, yearly: { remaining: 0 }, lifetime: { remaining: 0 } } }));
  await second;
  assert.equal(h.heroCTA.textContent, "See pricing — $19.99/year");

  // Older stale request finishes second with old available offers; must be ignored
  resolvers[0](Response.json({ offers: { monthly: { remaining: 50 }, yearly: { remaining: 50 }, lifetime: { remaining: 50 } } }));
  await first;
  assert.equal(h.heroCTA.textContent, "See pricing — $19.99/year");
  assert.equal(h.annualBadge.textContent, "Save 44%");
  assert.equal(h.pricingEyebrow.textContent, "§04 / Pricing");
});

test("annual savings compare available prices and impossible counts stay unknown", async () => {
  let monthly = 1;
  const h = createHarness(async () => Response.json({ offers: {
    monthly: { remaining: monthly }, yearly: { remaining: 0 }, lifetime: { remaining: 0 },
  } }));

  await h.triggerPageshow();
  assert.equal(h.annualBadge.hidden, true);
  assert.equal(h.heroCTA.textContent, "See launch pricing — from $0.99/mo");

  monthly = 0;
  await h.triggerVisibility();
  assert.equal(h.annualBadge.hidden, false);
  assert.equal(h.annualBadge.textContent, "Save 44%");

  for (const invalid of [101, -1, 1.5, "4", null]) {
    monthly = invalid;
    await h.triggerVisibility();
    assert.equal(h.annualBadge.hidden, true);
    assert.equal(h.cards.monthly.launch.hidden, true);
    assert.equal(h.cards.monthly.standard.hidden, false);
    assert.equal(h.cards.monthly.status.textContent, "100 launch discounts · check in app");
    assert.equal(h.cards.monthly.status.classes.size, 0);
    assert.equal(h.pricingEyebrow.textContent, "§04 / Pricing");
  }
});

test("keyboard stage selection moves focus and updates the panel's accessible outcome", () => {
  let focused;
  const tabs = ["working", "without", "restored"].map((mode) => {
    const tab = new EventTarget();
    tab.id = `tab-${mode}`;
    tab.dataset = { mode };
    tab.setAttribute = (name, value) => { tab[name] = value; };
    tab.focus = () => { focused = tab; };
    assert.match(html, new RegExp(`id="${tab.id}"[^>]+aria-controls="desktop-stage-panel"`));
    return tab;
  });
  const panel = { setAttribute(name, value) { this[name] = value; } };
  const caption = {};
  const badges = ["draft", "restored"].map((winState) => ({ dataset: { winState } }));
  const showcase = {
    dataset: {},
    querySelector(selector) {
      return { "#desktop-stage-panel": panel, "[data-stage-caption]": caption }[selector];
    },
    querySelectorAll(selector) {
      return { '.stage-switcher [role="tab"]': tabs, "[data-win-state]": badges }[selector];
    },
  };
  assert.match(html, /id="desktop-stage-panel"[^>]+aria-describedby="desktop-stage-outcome"[^>]+tabindex="0"/);
  assert.match(html, /id="desktop-stage-outcome" data-stage-caption>Restored/);
  createHarness(undefined, { ".desktop-showcase": showcase });

  function press(key, expectedIndex, expectedCaption, expectedBadges) {
    const event = new Event("keydown", { cancelable: true });
    Object.assign(event, { key });
    focused.dispatchEvent(event);
    const selected = tabs[expectedIndex];
    assert.equal(event.defaultPrevented, true);
    assert.equal(focused, selected);
    assert.equal(showcase.dataset.stageMode, selected.dataset.mode);
    assert.equal(panel["aria-labelledby"], selected.id);
    assert.equal(caption.textContent, expectedCaption);
    assert.deepEqual(badges.map((badge) => badge.textContent), expectedBadges);
    for (const tab of tabs) {
      assert.equal(tab["aria-selected"], String(tab === selected));
      assert.equal(tab.tabIndex, tab === selected ? 0 : -1);
    }
  }

  tabs[2].focus();
  press("ArrowRight", 0, "Active desk · Watching 4 open Office windows locally", ["Drafting", "Open"]);
  press("ArrowRight", 1, "Normal Mac restart · 0 documents or drafts restored", ["Closed", "Closed"]);
  press("End", 2, "Restored · 4 windows & positions recovered", ["Reopened", "Restored"]);
  press("Home", 0, "Active desk · Watching 4 open Office windows locally", ["Drafting", "Open"]);
  press("ArrowLeft", 2, "Restored · 4 windows & positions recovered", ["Reopened", "Restored"]);
});

test("Escape dismisses an open mobile menu and returns focus to its toggle", () => {
  let focused;
  const summary = { focus() { focused = this; } };
  const link = new EventTarget();
  const menu = {
    open: true,
    querySelector: (selector) => selector === "summary" ? summary : null,
    querySelectorAll: (selector) => selector === ".nav-mobile-panel a" ? [link] : [],
  };
  assert.match(html, /<details class="nav-mobile">\s*<summary>/);
  const h = createHarness(undefined, { ".nav-mobile": menu });
  focused = link;
  h.documentKeydown("ArrowRight");
  assert.equal(menu.open, true);
  assert.equal(focused, link);
  h.documentKeydown("Escape");
  assert.equal(menu.open, false);
  assert.equal(focused, summary);

  focused = link;
  h.documentKeydown("Escape");
  assert.equal(focused, link);
});
