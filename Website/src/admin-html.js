const CSS = `
  @font-face { font-family: Oswald; src: url("/fonts/admin-oswald-600.woff2") format("woff2"); font-weight: 600; font-display: swap; }
  @font-face { font-family: Inter; src: url("/fonts/admin-inter.woff2") format("woff2"); font-weight: 100 900; font-display: swap; }
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 16px;
    background: #161616; color: #f4f2ef; font: 15px/1.5 Inter, system-ui, sans-serif; }
  main { width: min(360px, 100%); padding: 28px 28px 24px; border: 1px solid #2a2a2a;
    border-top: 3px solid #e84057; border-radius: 3px; background: #1f1f1f; }
  h1 { margin: 0 0 6px; font: 600 22px/1.2 Oswald, "Arial Narrow", sans-serif; letter-spacing: .04em; text-transform: uppercase; }
  p { margin: 0 0 18px; color: #a8a59f; }
  .notice { color: #ff9aa6; }
  a { display: block; padding: 10px 14px; border-radius: 3px; background: #f4f2ef; color: #0a0a0a;
    text-align: center; text-decoration: none; font-weight: 600; }
  a:hover { background: #e84057; }
  a:focus-visible { outline: 2px solid #ff5468; outline-offset: 3px; }
`;

export function loginPage(message = "") {
  return `<!doctype html><html lang="en"><head><meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1"><meta name="robots" content="noindex,nofollow">
  <title>Sign in · Office Resume</title><link rel="icon" href="/favicon.svg"><style>${CSS}</style></head><body><main>
    <h1>Office Resume back office</h1>
    <p>Use the Google account authorized for Office Resume administration.</p>
    ${message ? '<p class="notice" role="status">' + message + '</p>' : ""}
    <a href="/admin/google">Sign in with Google</a>
  </main></body></html>`;
}
