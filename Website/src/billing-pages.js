import { plans } from "./launch-checkouts.js";
import { escapeHTML, renderBrandPage, siteURL } from "./brand-page.js";
import { htmlResponse } from "./http.js";

export const billingRefreshURL = "office-resume://account/complete?action=billingRefresh";

export function renderPricingPage({ entryToken, checkoutPath, offers, cancelled = false, siteOrigin = "" }) {
  const escapedEntry = escapeHTML(entryToken);
  const escapedCheckoutPath = escapeHTML(checkoutPath);
  const termsHref = escapeHTML(siteURL(siteOrigin, "/terms"));
  const notice = cancelled
    ? '<p class="notice" role="status">Checkout was canceled. You can choose a plan again below.</p>'
    : "";

  const planCards = Object.entries(plans).map(([key, plan]) => {
    const remaining = offers[key].remaining;
    const intro = remaining > 0;
    const featured = key === "yearly";
    const pill = key === "yearly" ? "Best value" : key === "lifetime" ? "One-time" : intro ? "Launch offer" : "";
    const slots = intro
      ? `<div class="plan-slots">${remaining === 1 ? "1 of 100 launch discounts left" : `${remaining} of 100 launch discounts left`}</div>`
      : "";
    return `<form class="plan-form${featured ? " is-featured" : ""}" method="POST" action="${escapedCheckoutPath}">
      <input type="hidden" name="entry" value="${escapedEntry}" />
      <input type="hidden" name="plan" value="${key}" />
      ${intro ? '<input type="hidden" name="offer" value="intro" />' : ""}
      <div class="plan-top">
        <strong class="plan-name">${plan.label}</strong>
        ${pill ? `<span class="plan-pill">${pill}</span>` : ""}
      </div>
      <div class="plan-price-wrap">
        <div class="price${intro ? " is-intro" : ""}">${intro ? plan.introductory : plan.regular}</div>
        ${intro ? `<span class="price-was">Regular ${plan.regular}</span>` : ""}
      </div>
      <div class="plan-terms">${plan.terms}</div>
      ${slots}
      <button type="submit" class="btn ${featured ? "btn-primary" : "btn-secondary"} btn-block">Continue with ${plan.label}</button>
    </form>`;
  }).join("");

  return renderBrandPage({
    title: "Choose a plan | Office Resume",
    eyebrow: "Choose a plan",
    heading: "Upgrade Office Resume",
    wide: true,
    siteOrigin,
    bodyHTML: `<p>Choose a plan when you are ready. Your 15-day trial requires no card and ends automatically.</p>
      <p class="caption">Payment starts at Stripe Checkout. Each launch discount is limited to 100 paid purchases per plan and one plan per verified account.</p>
      ${notice}
      <section class="plans" aria-label="Available plans">${planCards}</section>`,
    footerHTML: `<span>Prices in USD · Secure checkout via Stripe</span><a href="${termsHref}">Purchase terms</a>`,
  });
}

export function renderFailurePage({ title, message, status = 400, siteOrigin = "" }) {
  const safeTitle = title ?? "";
  return htmlResponse(renderBrandPage({
    title: safeTitle ? `${safeTitle} | Office Resume` : "Office Resume",
    eyebrow: "Account & billing",
    heading: safeTitle,
    siteOrigin,
    bodyHTML: `<p>${escapeHTML(message)}</p>
      <div class="actions"><a class="btn btn-secondary btn-block" href="${escapeHTML(billingRefreshURL)}">Open Office Resume</a></div>`,
    footerHTML: `<span>Need billing help?</span><a href="mailto:billing@officeresume.com">billing@officeresume.com</a>`,
  }), status);
}

export function renderCheckoutReturnPage({ callbackURL, siteOrigin = "" }) {
  const escapedURL = escapeHTML(callbackURL);
  const termsHref = escapeHTML(siteURL(siteOrigin, "/terms"));
  return htmlResponse(renderBrandPage({
    title: "Return to Office Resume",
    eyebrow: "Account & billing",
    heading: "Return to Office Resume",
    siteOrigin,
    bodyHTML: `<p>Open Office Resume to refresh your account and see your current plan.</p>
      <div class="actions"><a class="btn btn-primary btn-block" href="${escapedURL}">Open Office Resume</a></div>`,
    footerHTML: `<a href="${termsHref}">Purchase terms</a>`,
  }));
}
