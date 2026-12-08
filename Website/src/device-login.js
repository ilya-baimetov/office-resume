import { isDownloadID, markDownloadActivated } from "./downloads.js";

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

export function createDeviceRoutes({ store, options, devices, helpers }) {
    const { json, html, escape, body, send, random, url } = helpers;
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
            if (!tokenPattern.test(code ?? "")) return html("<p>The sign-in link is invalid.</p>", 400);
            if (request.method === "GET") {
                const action = escape(url(path, endpoint.origin, options).pathname);
                return html(`<!doctype html><meta charset="utf-8"><title>Sign in to Office Resume</title>
<p>Confirm sign-in on the Mac where you requested this link.</p>
<form method="post" action="${action}"><input type="hidden" name="code" value="${code}">
<button type="submit">Confirm email</button></form>`);
            }
            const email = await devices.approve(code);
            if (!email) return html("<p>This sign-in link has expired. Open Office Resume and request a new one.</p>", 401);
            await store().ensureTrialStart(email);
            return html(`<!doctype html><meta charset="utf-8"><title>Open Office Resume</title>
<p>Email confirmed. Finish signing in on the Mac where you started.</p>
<p><a href="office-resume://account/complete?code=${code}">Open Office Resume</a></p>`);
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
