import { isDownloadID, markDownloadActivated } from "./downloads.js";
import { escapeHTML, renderBrandPage, siteURL } from "./brand-page.js";

const tokenPattern = /^[a-f0-9]{64}$/;
const validEmail = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const capacityWindow = 15 * 60_000;

export async function digest(value) {
    const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
    return Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, "0")).join("");
}

export class DeviceLoginStore {
    constructor(db, now) {
        this.db = db;
        this.now = now;
        this.memory = { links: new Map(), limits: new Map() };
    }

    async limit(key, limit) {
        const now = this.now();
        const bucket = Math.floor(now / capacityWindow);
        if (this.db) {
            const row = await this.db.prepare(
                "INSERT INTO login_limits (key, bucket, requests) VALUES (?, ?, 1) " +
                "ON CONFLICT(key) DO UPDATE SET bucket = excluded.bucket, requests = CASE " +
                "WHEN excluded.bucket = login_limits.bucket THEN requests + 1 ELSE 1 END RETURNING requests"
            ).bind(key, bucket).first();
            return row.requests <= limit;
        }
        const previous = this.memory.limits.get(key);
        const requests = previous?.bucket === bucket ? previous.requests + 1 : 1;
        this.memory.limits.set(key, { bucket, requests });
        return requests <= limit;
    }

    async put(token, email, challenge) {
        const key = await digest(token);
        const now = this.now();
        const expiry = now + capacityWindow;
        if (this.db) {
            await this.db.batch([
                this.db.prepare("DELETE FROM device_logins WHERE expires_at <= ?").bind(now),
                this.db.prepare("DELETE FROM login_limits WHERE bucket < ?").bind(Math.floor(now / capacityWindow) - 1),
                this.db.prepare("INSERT INTO device_logins (token_hash, email, challenge, expires_at) VALUES (?, ?, ?, ?)")
                    .bind(key, email, challenge, expiry),
            ]);
        } else {
            this.memory.links.set(key, { email, challenge, expiry, approved: false });
        }
    }

    async approve(token) {
        const key = await digest(token);
        const now = this.now();
        if (this.db) {
            const approved = await this.db.prepare(
                "UPDATE device_logins SET approved = 1 WHERE token_hash = ? AND expires_at > ? RETURNING email"
            ).bind(key, now).first();
            return approved?.email;
        }
        const row = this.memory.links.get(key);
        if (!row || row.expiry <= now) return undefined;
        row.approved = true;
        return row.email;
    }

    async status(token) {
        const key = await digest(token);
        const now = this.now();
        if (this.db) {
            const row = await this.db.prepare(
                "SELECT approved FROM device_logins WHERE token_hash = ? AND expires_at > ?"
            ).bind(key, now).first();
            if (!row) return "unavailable";
            return row.approved === 1 ? "approved" : "pending";
        }
        const row = this.memory.links.get(key);
        if (!row || row.expiry <= now) return "unavailable";
        return row.approved ? "approved" : "pending";
    }

    async redeem(token, verifier) {
        const key = await digest(token);
        const challenge = await digest(verifier);
        const now = this.now();
        if (this.db) {
            const row = await this.db.prepare(
                "DELETE FROM device_logins WHERE token_hash = ? AND challenge = ? AND approved = 1 AND expires_at > ? RETURNING email"
            ).bind(key, challenge, now).first();
            return row?.email;
        }
        const row = this.memory.links.get(key);
        if (!row?.approved || row.expiry <= now || row.challenge !== challenge) return undefined;
        this.memory.links.delete(key);
        return row.email;
    }
}

function renderConfirmedPage(code, siteOrigin) {
    const supportHref = escapeHTML(siteURL(siteOrigin, "/#support"));
    return renderBrandPage({
        title: "Open Office Resume",
        eyebrow: "Email confirmed",
        heading: "Open Office Resume to finish",
        siteOrigin,
        bodyHTML: `<p>Email confirmed. Click below on the Mac where you started sign-in to finish connecting Office Resume.</p>
<div class="actions"><a class="btn btn-primary btn-block" href="office-resume://account/complete?code=${code}">Open Office Resume</a></div>
<p class="caption" style="margin-top:16px;margin-bottom:0">Confirmed on another device? Reopen the sign-in link from your email on the Mac where you started sign-in. The link expires after 15 minutes and can complete one sign-in.</p>`,
        footerHTML: `<span>Office Resume for Mac</span><a href="${supportHref}">Need help?</a>`,
    });
}

function unavailablePage(siteOrigin, homeHref) {
    return renderBrandPage({
        title: "Sign-in link unavailable | Office Resume",
        eyebrow: "Sign-in link unavailable",
        heading: "Request a new sign-in link",
        siteOrigin,
        bodyHTML: `<p>This link is no longer available. Open Office Resume on your Mac and request a new link.</p>`,
        footerHTML: `<a href="${homeHref}">Back to Office Resume</a><span>contact@officeresume.com</span>`,
    });
}

export function createDeviceRoutes({ store, options, devices, helpers }) {
    const { json, html, body, send, random, url } = helpers;
    const siteOrigin = options?.siteOrigin ?? "";
    const homeHref = escapeHTML(siteURL(siteOrigin, "/"));
    const privacyHref = escapeHTML(siteURL(siteOrigin, "/privacy"));
    return async (request, path) => {
        const endpoint = new URL(request.url);
        if (request.method === "POST" && path === "/auth/device/start") {
            const { email, challenge } = await body(request);
            const account = typeof email === "string" ? email.trim().toLowerCase() : "";
            if (account.length > 254 || !validEmail.test(account) || typeof challenge !== "string" || !tokenPattern.test(challenge)) {
                return json({ error: "Enter a valid email address." }, 400);
            }
            const ip = request.headers.get("CF-Connecting-IP") ?? "local";
            const [emailAllowed, clientAllowed] = await Promise.all([
                devices.limit(await digest("email:" + account), 3), devices.limit(await digest("IP:" + ip), 18),
            ]);
            if (!emailAllowed || !clientAllowed) return json({ error: "Wait 15 minutes before requesting another link." }, 429);
            const token = random();
            await devices.put(token, account, challenge);
            const verify = url("/auth/device/verify", endpoint.origin, options);
            verify.searchParams.set("code", token);
            try { await send({ email: account, verifyURL: verify.toString(), options }); }
            catch { return json({ error: "Sign-in email is temporarily unavailable." }, 503); }
            return json({ ok: true }, 202);
        }
        if (path === "/auth/device/verify" && ["GET", "POST"].includes(request.method)) {
            const code = request.method === "GET" ? endpoint.searchParams.get("code") : (await body(request)).code;
            if (!tokenPattern.test(code ?? "")) {
                return html(renderBrandPage({
                    title: "Invalid sign-in link | Office Resume",
                    eyebrow: "Sign-in link invalid",
                    heading: "This sign-in link isn’t valid",
                    siteOrigin,
                    bodyHTML: `<p>Open Office Resume from your Mac’s menu bar, click <strong>Sign In…</strong> on the Access row, and request a fresh link.</p>`,
                    footerHTML: `<a href="${homeHref}">Back to Office Resume</a><span>contact@officeresume.com</span>`,
                }), 400);
            }
            if (request.method === "GET") {
                const status = await devices.status(code);
                if (status === "unavailable") return html(unavailablePage(siteOrigin, homeHref), 401);
                if (status === "approved") return html(renderConfirmedPage(code, siteOrigin));
                const action = escapeHTML(url(path, endpoint.origin, options).pathname);
                return html(renderBrandPage({
                    title: "Sign in to Office Resume",
                    eyebrow: "Verify email",
                    heading: "Confirm your sign-in",
                    siteOrigin,
                    bodyHTML: `<p>Confirm sign-in for the Mac where you requested this link. Your 30-day free trial starts on your first verified sign-in—no card required.</p>
<form class="actions" method="post" action="${action}"><input type="hidden" name="code" value="${code}">
<button type="submit" class="btn btn-primary btn-block">Confirm email</button></form>`,
                    footerHTML: `<span>Links expire after 15 minutes</span><a href="${privacyHref}">Privacy notice</a>`,
                }));
            }
            const email = await devices.approve(code);
            if (!email) return html(unavailablePage(siteOrigin, homeHref), 401);
            await store().ensureTrialStart(email);
            return html(renderConfirmedPage(code, siteOrigin));
        }
        if (request.method === "POST" && path === "/auth/device/exchange") {
            const { code, verifier, downloadID } = await body(request);
            if (!tokenPattern.test(code ?? "") || !tokenPattern.test(verifier ?? "")) {
                return json({ error: "Start sign-in again from Office Resume." }, 400);
            }
            const email = await devices.redeem(code, verifier);
            if (!email) return json({ error: "This link has expired or belongs to another sign-in." }, 401);
            const sessionToken = await store().createSession(email);
            await store().ensureTrialStart(email);
            const downloadLinked = devices.db && isDownloadID(downloadID)
                && await markDownloadActivated(devices.db, downloadID, email);
            return json(downloadLinked ? { sessionToken, downloadLinked: true } : { sessionToken });
        }
        return undefined;
    };
}
