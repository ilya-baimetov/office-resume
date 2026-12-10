const CSS = `
  :root { color-scheme: light dark; font: 15px/1.5 system-ui, sans-serif; background: #f8f7f4; color: #201b1b; }
  * { box-sizing: border-box; }
  body { margin: 0; padding: 24px; }
  main { max-width: 440px; margin: 12vh auto 0; padding: 28px; background: #fff; border: 1px solid #e6dfdb; border-radius: 12px; }
  h1 { font: 700 29px/1.2 Georgia, serif; margin: 0 0 12px; }
  p { margin: 0 0 16px; }
  a { display: inline-block; border-radius: 7px; padding: 9px 14px; background: #a81834; color: white; text-decoration: none; }
  a:focus-visible { outline: 2px solid #a81834; outline-offset: 4px; }
  .notice { border-left: 3px solid #a81834; padding-left: 9px; }
  @media (prefers-color-scheme: dark) {
    :root { background: #1b1617; color: #f9f3ef; }
    main { background: #291f22; border-color: #4b3a40; }
    a { background: #c42b4d; }
  }
`;

export function loginPage(message = "") {
  return `<!doctype html><html lang="en"><head><meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1"><meta name="robots" content="noindex,nofollow">
  <title>Sign in · Office Resume</title><style>${CSS}</style></head><body><main>
    <h1>Office Resume back office</h1>
    ${message ? '<p class="notice" role="status">' + message + '</p>' : ""}
    <p>Use the Google account authorized for Office Resume administration.</p>
    <a href="/admin/google">Sign in with Google</a>
  </main></body></html>`;
}
