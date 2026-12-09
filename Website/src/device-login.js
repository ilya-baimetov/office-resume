import { isDownloadID, markDownloadActivated } from "./downloads.js";
import { APP_SESSION_MILLIS, SIGN_IN_MILLIS, TRIAL_MILLIS, accountConfirmation } from "./accounts.js";
import { escapeHTML, renderBrandPage, siteURL } from "./brand-page.js";
import { logFailure } from "./operations.js";

const tokenPattern = /^[a-f0-9]{64}$/;
const validEmail = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const capacityWindow = SIGN_IN_MILLIS;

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
            const start = bucket * capacityWindow;
            const row = await this.db.prepare(`
                INSERT INTO limits (key, window_started_at, request_count, expires_at) VALUES (?, ?, 1, ?)
                ON CONFLICT(key) DO UPDATE SET
                    request_count = CASE WHEN limits.window_started_at = excluded.window_started_at
                        THEN limits.request_count + 1 ELSE 1 END,
                    window_started_at = excluded.window_started_at, expires_at = excluded.expires_at
                WHERE excluded.window_started_at >= limits.window_started_at RETURNING request_count`)
                .bind(key, start, start + capacityWindow).first();
            return Boolean(row && row.request_count <= limit);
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
            await this.db.prepare(`
                INSERT INTO challenges (code_hash, email, verifier_hash, created_at, expires_at) VALUES (?, ?, ?, ?, ?)`)
                .bind(key, email, challenge, now, expiry).run();
        } else {
            this.memory.links.set(key, { email, challenge, expiry, approved: false });
        }
    }

    async approve(token) {
        const key = await digest(token);
        const now = this.now();
        if (this.db) {
            const [, approved] = await this.db.batch([
                this.db.prepare(`INSERT INTO accounts (email, created_at, email_verified_at, trial_started_at, trial_ends_at)
                    SELECT email, ?2, ?2, ?2, ?3 FROM challenges
                    WHERE code_hash = ?1 AND verifier_hash IS NOT NULL AND expires_at > ?2 ${accountConfirmation}`)
                    .bind(key, now, now + TRIAL_MILLIS),
                this.db.prepare(`UPDATE challenges SET approved_at = COALESCE(approved_at, ?2),
                    account_id = COALESCE(account_id, (SELECT id FROM accounts WHERE accounts.email = challenges.email))
                    WHERE code_hash = ?1 AND verifier_hash IS NOT NULL AND expires_at > ?2 RETURNING email`)
                    .bind(key, now),
            ]);
            return approved.results[0]?.email;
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
                "SELECT approved_at FROM challenges WHERE code_hash = ? AND verifier_hash IS NOT NULL AND expires_at > ?"
            ).bind(key, now).first();
            if (!row) return "unavailable";
            return row.approved_at !== null ? "approved" : "pending";
        }
        const row = this.memory.links.get(key);
        if (!row || row.expiry <= now) return "unavailable";
        return row.approved ? "approved" : "pending";
    }

    async exchange(token, verifier, sessionToken) {
        const key = await digest(token);
        const challenge = await digest(verifier);
        const now = this.now();
        if (this.db) {
            const match = "code_hash = ?1 AND verifier_hash = ?2 AND account_id IS NOT NULL AND approved_at IS NOT NULL AND expires_at > ?3";
            const [, redemption] = await this.db.batch([
                this.db.prepare(`INSERT INTO sessions (token_hash, account_id, kind, created_at, expires_at)
                    SELECT ?4, account_id, 'app', ?3, ?5 FROM challenges WHERE ${match}`)
                    .bind(key, challenge, now, await digest(sessionToken), now + APP_SESSION_MILLIS),
                this.db.prepare(`DELETE FROM challenges WHERE ${match} RETURNING account_id AS id, email`)
                    .bind(key, challenge, now),
            ]);
            return redemption.results[0];
        }
        const row = this.memory.links.get(key);
        if (!row?.approved || row.expiry <= now || row.challenge !== challenge) return undefined;
        this.memory.links.delete(key);
        return { email: row.email };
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

export function createDeviceRoutes({ store, options, devices, canSignIn, helpers }) {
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
            if (!await canSignIn(account)) return json({ ok: true }, 202);
            const token = random();
            await devices.put(token, account, challenge);
            const verify = url("/auth/device/verify", endpoint.origin, options);
            verify.searchParams.set("code", token);
            try {
                const messageID = await send({ email: account, verifyURL: verify.toString(), options });
                const hasMessageID = typeof messageID === "string" &&
                    /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(messageID);
                console.info({ event: "email_accepted", operation: "resend.sign_in", ...(hasMessageID && { messageID }) });
            } catch (error) {
                logFailure("resend.sign_in", error,
                    error?.name === "ResendConfigurationError" ? { reason: "missing_configuration" } : {});
                return json({ error: "Sign-in email is temporarily unavailable." }, 503);
            }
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
                    bodyHTML: `<p>Confirm sign-in for the Mac where you requested this link. Your 15-day free trial starts on your first verified sign-in—no card required.</p>
<form class="actions" method="post" action="${action}"><input type="hidden" name="code" value="${code}">
<button type="submit" class="btn btn-primary btn-block">Confirm email</button></form>`,
                    footerHTML: `<span>Links expire after 15 minutes</span><a href="${privacyHref}">Privacy notice</a>`,
                }));
            }
            const email = await devices.approve(code);
            if (!email) return html(unavailablePage(siteOrigin, homeHref), 401);
            if (!devices.db) await store().ensureTrialStart(email);
            return html(renderConfirmedPage(code, siteOrigin));
        }
        if (request.method === "POST" && path === "/auth/device/exchange") {
            const { code, verifier, downloadID } = await body(request);
            if (!tokenPattern.test(code ?? "") || !tokenPattern.test(verifier ?? "")) {
                return json({ error: "Start sign-in again from Office Resume." }, 400);
            }
            const candidate = random();
            const account = await devices.exchange(code, verifier, candidate);
            if (!account) return json({ error: "This link has expired or belongs to another sign-in." }, 401);
            const sessionToken = devices.db ? candidate : await store().createSession(account.email);
            const downloadLinked = devices.db && isDownloadID(downloadID)
                && await markDownloadActivated(devices.db, downloadID, account.id);
            return json(downloadLinked ? { sessionToken, downloadLinked: true } : { sessionToken });
        }
        return undefined;
    };
}
