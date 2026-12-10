export const BRAND_MARK_SVG = `<svg width="28" height="28" viewBox="0 0 32 32" fill="none" aria-hidden="true">
  <rect x="1" y="1" width="30" height="30" rx="7.5" fill="#0a0a0a"/>
  <rect x="5.5" y="6.5" width="15" height="12" rx="2.5" fill="#e84057"/>
  <rect x="9.5" y="10.5" width="17" height="14" rx="2.8" fill="#ffffff"/>
  <path d="M9.5 13.6h17" stroke="#ebe7e4" stroke-width="1"/>
  <path d="M21.4 18.4a3.7 3.7 0 1 1-1-3.3" stroke="#b92e47" stroke-width="2" stroke-linecap="round"/>
  <path d="M21.5 13.3l.6 3.1-3-.6 2.4-2.5z" fill="#b92e47"/>
</svg>`;

const INLINE_CSS = `
  :root {
    color-scheme: light;
    --c-bg: #ffffff;
    --c-bg-soft: #f7f7f6;
    --c-bg-mute: #efeeec;
    --c-ink: #0a0a0a;
    --c-ink-2: #2a2a2a;
    --c-ink-3: #3a3a3a;
    --c-ink-4: #5a5a5a;
    --c-ink-5: #707070;
    --c-line: #e6e4e0;
    --c-line-2: #d6d3cd;
    --c-red: #e84057;
    --c-red-deep: #c43a50;
    --c-red-text: #9b1f38;
    --c-red-soft: #fbe6ea;
    --c-red-tint: rgba(232, 64, 87, 0.08);
    --f-sans: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    --f-mono: "SF Mono", ui-monospace, Menlo, Consolas, monospace;
  }
  *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    min-block-size: 100dvh;
    font-family: var(--f-sans);
    background-color: var(--c-bg-soft);
    background-image:
      linear-gradient(rgba(10, 10, 10, 0.035) 1px, transparent 1px),
      linear-gradient(90deg, rgba(10, 10, 10, 0.035) 1px, transparent 1px);
    background-size: 56px 56px;
    color: var(--c-ink);
    line-height: 1.6;
    display: flex;
    flex-direction: column;
    -webkit-font-smoothing: antialiased;
  }
  :where(a, button):focus-visible { outline: 2px solid var(--c-red-deep); outline-offset: 3px; }
  header {
    background: rgba(255, 255, 255, 0.94);
    border-bottom: 1px solid var(--c-line);
    padding: 14px 24px;
  }
  .header-inner {
    max-width: 980px;
    margin-inline: auto;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 16px;
  }
  .brand {
    display: inline-flex;
    align-items: center;
    gap: 10px;
    color: var(--c-ink);
    text-decoration: none;
    font-weight: 800;
    font-size: 1rem;
    letter-spacing: -0.025em;
  }
  .brand-tag {
    font-family: var(--f-mono);
    font-size: 0.66rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    text-transform: uppercase;
    padding: 2px 6px;
    border-radius: 2px;
    background: var(--c-bg-mute);
    color: var(--c-ink-4);
    border: 1px solid var(--c-line);
  }
  .header-link {
    font-family: var(--f-mono);
    font-size: 0.76rem;
    color: var(--c-ink-4);
    text-decoration: none;
  }
  .header-link:hover { color: var(--c-ink); }
  main {
    flex: 1;
    width: 100%;
    padding: 40px 20px 56px;
    display: flex;
    align-items: flex-start;
    justify-content: center;
  }
  .shell {
    width: 100%;
    max-width: 540px;
    background: var(--c-bg);
    border: 1.5px solid var(--c-ink);
    border-top: 4px solid var(--c-red);
    border-radius: 6px;
    padding: 32px 28px;
    box-shadow: 0 1px 2px rgba(10, 10, 10, 0.05), 0 6px 18px rgba(10, 10, 10, 0.08);
  }
  .shell.is-wide { max-width: 980px; }
  .eyebrow {
    display: inline-flex;
    align-items: center;
    gap: 9px;
    font-family: var(--f-mono);
    font-size: 0.72rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    text-transform: uppercase;
    color: var(--c-red-text);
    margin-bottom: 12px;
  }
  .eyebrow::before { content: ""; width: 16px; height: 2px; background: var(--c-red); }
  h1 {
    font-size: clamp(1.65rem, 1.25rem + 1.5vw, 2.25rem);
    font-weight: 800;
    letter-spacing: -0.035em;
    line-height: 1.1;
    margin-bottom: 12px;
    text-wrap: balance;
  }
  p { color: var(--c-ink-3); font-size: 0.96rem; margin-bottom: 14px; text-wrap: pretty; }
  .caption { color: var(--c-ink-4); font-size: 0.86rem; }
  .notice {
    background: var(--c-red-tint);
    border: 1px solid var(--c-red-soft);
    border-left: 3px solid var(--c-red);
    color: var(--c-ink);
    padding: 12px 14px;
    border-radius: 3px;
    font-size: 0.9rem;
    margin-block: 16px;
  }
  .actions { margin-top: 22px; display: grid; gap: 10px; }
  .btn {
    appearance: none;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-block-size: 46px;
    padding: 12px 20px;
    border-radius: 3px;
    font-family: var(--f-sans);
    font-size: 0.94rem;
    font-weight: 600;
    text-decoration: none;
    cursor: pointer;
    border: 1px solid transparent;
    transition: background-color 0.16s ease, border-color 0.16s ease, transform 0.14s ease;
  }
  .btn:active { transform: scale(0.98); }
  .btn-primary { background: var(--c-ink); color: #ffffff; border-color: var(--c-ink); }
  .btn-primary:hover { background: var(--c-red-deep); border-color: var(--c-red-deep); }
  .btn-secondary { background: var(--c-bg); color: var(--c-ink); border-color: var(--c-line-2); }
  .btn-secondary:hover { border-color: var(--c-ink); background: var(--c-bg-soft); }
  .btn-block { width: 100%; }
  .plans {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 16px;
    margin-top: 24px;
  }
  .plan-form {
    position: relative;
    display: flex;
    flex-direction: column;
    gap: 12px;
    background: var(--c-bg-soft);
    border: 1px solid var(--c-line-2);
    border-radius: 6px;
    padding: 20px;
  }
  .plan-form.is-featured {
    background: var(--c-bg);
    border: 2px solid var(--c-ink);
    border-top: 4px solid var(--c-red);
  }
  .plan-top {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }
  .plan-name { font-size: 1.15rem; font-weight: 800; letter-spacing: -0.02em; color: var(--c-ink); }
  .plan-pill {
    font-family: var(--f-mono);
    font-size: 0.66rem;
    font-weight: 700;
    letter-spacing: 0.06em;
    text-transform: uppercase;
    padding: 3px 7px;
    border-radius: 2px;
    background: var(--c-red-tint);
    color: var(--c-red-text);
  }
  .plan-price-wrap { padding-bottom: 12px; border-bottom: 1px solid var(--c-line); }
  .price { font-size: 1.45rem; font-weight: 800; letter-spacing: -0.03em; color: var(--c-ink); line-height: 1.2; }
  .price.is-intro { color: var(--c-red-text); }
  .price-was {
    display: inline-block;
    margin-top: 4px;
    font-family: var(--f-mono);
    font-size: 0.78rem;
    color: var(--c-ink-5);
    text-decoration: line-through;
  }
  .plan-terms { font-size: 0.86rem; color: var(--c-ink-3); flex-grow: 1; }
  .plan-slots {
    font-family: var(--f-mono);
    font-size: 0.72rem;
    font-weight: 600;
    color: var(--c-red-text);
    background: var(--c-red-tint);
    border: 1px solid var(--c-red-soft);
    padding: 6px 9px;
    border-radius: 3px;
  }
  .shell-footer {
    margin-top: 24px;
    padding-top: 16px;
    border-top: 1px solid var(--c-line);
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    font-family: var(--f-mono);
    font-size: 0.74rem;
    color: var(--c-ink-5);
  }
  .shell-footer a { color: var(--c-ink); font-weight: 600; text-underline-offset: 0.18em; }
  .shell-footer a:hover { color: var(--c-red-text); }
  @media (max-width: 820px) {
    .plans { grid-template-columns: 1fr; }
  }
  @media (max-width: 560px) {
    .shell { padding: 24px 18px; }
    main { padding: 24px 14px 40px; }
  }
`;

export function escapeHTML(value) {
  return String(value ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

export function siteURL(siteOrigin, path) {
  return String(siteOrigin ?? "").replace(/\/+$/, "") + path;
}

export function renderBrandPage({
  title = "Office Resume",
  eyebrow = "",
  heading = "",
  bodyHTML = "",
  wide = false,
  footerHTML = "",
  siteOrigin = "",
} = {}) {
  const safeTitle = escapeHTML(title || "Office Resume");
  const safeEyebrow = escapeHTML(eyebrow);
  const safeHeading = escapeHTML(heading);
  const homeHref = escapeHTML(siteURL(siteOrigin, "/"));
  return `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>${safeTitle}</title>
    <style>${INLINE_CSS}</style>
  </head>
  <body>
    <header>
      <div class="header-inner">
        <a class="brand" href="${homeHref}">
          ${BRAND_MARK_SVG}
          <span>Office Resume</span>
          <span class="brand-tag">Mac</span>
        </a>
        <a class="header-link" href="${homeHref}">Home</a>
      </div>
    </header>
    <main>
      <section class="shell${wide ? " is-wide" : ""}">
        ${safeEyebrow ? `<span class="eyebrow">${safeEyebrow}</span>` : ""}
        <h1>${safeHeading}</h1>
        ${bodyHTML}
        ${footerHTML ? `<div class="shell-footer">${footerHTML}</div>` : ""}
      </section>
    </main>
  </body>
</html>`;
}
