import assert from "node:assert/strict";
import { database } from "../test-support/d1.js";
import test from "node:test";
import { createApp, D1EntitlementStore } from "../src/billing.js";
import { digest } from "../src/device-login.js";

const origin = "https://billing.example.test";
const email = "reader@example.test";
const verifier = "8".repeat(64);

function fixture(t) {
  let time = Date.UTC(2026, 11, 7);
  const now = () => time;
  const { db: d1 } = database(t);
  const store = new D1EntitlementStore({ d1, now });
  let verifyURL;
  const app = createApp(store, {
    now,
    siteOrigin: "https://public.example.test/",
    emailSender: async message => { verifyURL = message.verifyURL; },
  });
  const post = (url, payload) => app(new Request(new URL(url, origin), {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload),
  }));
  async function start() {
    assert.equal((await post("/auth/device/start", { email, challenge: await digest(verifier) })).status, 202);
    return new URL(verifyURL);
  }
  return { app, post, start, store, advance: milliseconds => { time += milliseconds; } };
}

async function assertUnavailable(response) {
  assert.equal(response.status, 401);
  const html = await response.text();
  assert.match(html, /Request a new sign-in link/);
  assert.doesNotMatch(html, /<form\b|href="office-resume:/);
}

test("the reopened email link hands the original Mac a redeemable callback", async t => {
  const { app, post, start, store } = fixture(t);
  const link = await start();
  const code = link.searchParams.get("code");
  const confirm = await app(new Request(link));
  assert.equal(confirm.status, 200);
  assert.match(await confirm.text(), /<form\b/);
  assert.equal((await post(link.pathname, { code })).status, 200);

  const reopened = await app(new Request(link));
  assert.equal(reopened.status, 200);
  const html = await reopened.text();
  const href = html.match(/href="(office-resume:[^"]+)"/)?.[1];
  assert.ok(href, "Reopened link includes the Mac callback");
  const callback = new URL(href);
  assert.equal(callback.host, "account");
  assert.equal(callback.pathname, "/complete");
  const callbackCode = callback.searchParams.get("code");
  assert.match(callbackCode, /^[a-f0-9]{64}$/);
  const exchange = () => post("/auth/device/exchange", { code: callbackCode, verifier });
  const session = await exchange();
  assert.equal(session.status, 200);
  assert.equal((await store.sessionByToken((await session.json()).sessionToken)).email, email);
  assert.equal((await exchange()).status, 401);
  await assertUnavailable(await app(new Request(link)));
  await assertUnavailable(await post(link.pathname, { code }));
});

test("D1 verification pages expire pending and approved links at the exact deadline", async t => {
  const { app, post, start, advance } = fixture(t);
  const pending = await start();
  const approved = await start();
  const code = approved.searchParams.get("code");
  assert.equal((await post(approved.pathname, { code })).status, 200);
  advance(15 * 60_000 - 1);

  const pendingPage = await app(new Request(pending));
  assert.equal(pendingPage.status, 200);
  assert.match(await pendingPage.text(), /<form\b/);
  const approvedPage = await app(new Request(approved));
  assert.equal(approvedPage.status, 200);
  assert.match(await approvedPage.text(), /href="office-resume:/);

  advance(1);
  for (const link of [pending, approved]) {
    await assertUnavailable(await app(new Request(link)));
    await assertUnavailable(await post(link.pathname, { code: link.searchParams.get("code") }));
  }
  assert.equal((await post("/auth/device/exchange", { code, verifier })).status, 401);
  const missing = new URL(approved);
  missing.searchParams.set("code", "f".repeat(64));
  await assertUnavailable(await app(new Request(missing)));
});


test("a valid sign-in can link the original download and non-string fields are rejected", async t => {
  const { post, start, store } = fixture(t);
  assert.equal((await post("/auth/device/verify", { code: 123 })).status, 400);
  assert.equal((await post("/auth/device/exchange", { code: null, verifier: [] })).status, 400);
  const id = crypto.randomUUID();
  await store.d1.prepare("INSERT INTO downloads (id, downloaded_at) VALUES (?, ?)").bind(id, store.now()).run();
  const code = (await start()).searchParams.get("code");
  assert.equal((await post("/auth/device/verify", { code })).status, 200);
  const session = await post("/auth/device/exchange", { code, verifier, downloadID: id });
  assert.equal(session.status, 200);
  assert.equal((await session.json()).downloadLinked, true);
  assert.ok((await store.d1.prepare("SELECT activated_at FROM downloads WHERE id = ?").bind(id).first()).activated_at);
});
