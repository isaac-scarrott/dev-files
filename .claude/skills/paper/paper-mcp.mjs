// The skill's one Paper MCP client. Remote (`https://mcp.paper.design`) by default, with OAuth
// device sign-in cached under `${XDG_CONFIG_HOME:-~/.config}/paper-skill/auth.json`; `PAPER_MCP=local`
// talks to Paper desktop's local endpoint (http://127.0.0.1:29979/mcp) with no auth.
// Node built-ins and global fetch only.
import { spawn } from "node:child_process";
import { chmodSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const LOCAL_URL = "http://127.0.0.1:29979/mcp";
const REMOTE_URL = "https://mcp.paper.design";
/** Resolved endpoint: `PAPER_MCP=local` → desktop app; any other value is used as the URL; default remote. */
export const PAPER_MCP = process.env.PAPER_MCP === "local" ? LOCAL_URL : process.env.PAPER_MCP || REMOTE_URL;
const LOCAL = ["127.0.0.1", "localhost", "[::1]"].includes(new URL(PAPER_MCP).hostname);

const AUTH_FILE = join(process.env.XDG_CONFIG_HOME || join(homedir(), ".config"), "paper-skill", "auth.json");
const PROTOCOL_VERSION = "2025-03-26";
const CLIENT_NAME = "paper-skill";
const DEVICE_GRANT = "urn:ietf:params:oauth:grant-type:device_code";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------- auth (remote only) ----------
let auth = null; // { issuer, client_id, access_token, refresh_token, expires_at (ms) }
let authLoaded = false;
let authMeta = null; // authorization server metadata, discovered once per process
let tokenPromise = null; // one token acquisition at a time
let deviceFlowUsed = false; // the interactive sign-in runs at most once per process

function loadAuth() {
    if (authLoaded) return auth;
    authLoaded = true;
    try { auth = JSON.parse(readFileSync(AUTH_FILE, "utf8")); } catch { auth = {}; }
    if (!auth || typeof auth !== "object") auth = {};
    return auth;
}
function saveAuth() {
    loadAuth();
    const dir = dirname(AUTH_FILE);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    chmodSync(dir, 0o700);
    const tmp = `${AUTH_FILE}.tmp-${process.pid}`;
    writeFileSync(tmp, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600 });
    chmodSync(tmp, 0o600);
    renameSync(tmp, AUTH_FILE);
}
async function getJson(url, what, init) {
    let res;
    try { res = await fetch(url, init); } catch (e) { throw new Error(`Paper ${what} request failed: ${url}: ${e.cause?.message ?? e.message}`); }
    const text = await res.text();
    if (!res.ok) throw new Error(`Paper ${what} failed: HTTP ${res.status} ${text.slice(0, 500)}`);
    try { return JSON.parse(text); } catch { throw new Error(`Paper ${what} returned no JSON: ${text.slice(0, 200)}`); }
}

/** Authorization server metadata, discovered from the protected-resource metadata named by the endpoint's 401. */
async function discover() {
    if (authMeta) return authMeta;
    let metaUrl = null;
    try {
        const probe = await fetch(PAPER_MCP, {
            method: "POST",
            headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream" },
            body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
        });
        const www = probe.headers.get("www-authenticate") ?? "";
        const m = /resource_metadata="([^"]+)"/.exec(www);
        if (m) metaUrl = m[1];
        await probe.text().catch(() => {});
    } catch (e) {
        throw new Error(`Paper MCP unreachable at ${PAPER_MCP}: ${e.cause?.message ?? e.message}`);
    }
    metaUrl ??= new URL("/.well-known/oauth-protected-resource", PAPER_MCP).href;
    const pr = await getJson(metaUrl, "protected-resource metadata");
    const issuer = pr.authorization_servers?.[0];
    if (!issuer) throw new Error(`Paper protected-resource metadata (${metaUrl}) names no authorization server`);
    const asMeta = await getJson(`${issuer.replace(/\/+$/, "")}/.well-known/oauth-authorization-server`, "authorization-server metadata");
    const meta = { ...asMeta, issuer: asMeta.issuer ?? issuer };
    for (const k of ["device_authorization_endpoint", "token_endpoint"]) if (!meta[k]) throw new Error(`Paper authorization server metadata lacks ${k}`);
    authMeta = meta;
    return meta;
}

/** Dynamic client registration (public client, device_code + refresh_token), persisted before sign-in. */
async function ensureClient(meta) {
    loadAuth();
    if (auth.client_id && auth.issuer === meta.issuer) return auth.client_id;
    if (!meta.registration_endpoint) throw new Error("Paper authorization server offers no registration_endpoint");
    // The server requires a non-empty redirect_uris even for a device-flow client, which never redirects.
    const body = { client_name: CLIENT_NAME, grant_types: [DEVICE_GRANT, "refresh_token"], token_endpoint_auth_method: "none", redirect_uris: ["http://127.0.0.1/callback"] };
    const reg = await getJson(meta.registration_endpoint, `client registration: POST ${JSON.stringify(body)}`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json" },
        body: JSON.stringify(body),
    });
    if (!reg.client_id) throw new Error(`Paper client registration returned no client_id: ${JSON.stringify(reg).slice(0, 300)}`);
    auth = { issuer: meta.issuer, client_id: reg.client_id };
    saveAuth();
    return reg.client_id;
}

function storeTokens(meta, tok) {
    const refresh = tok.refresh_token ?? auth.refresh_token;
    auth = {
        issuer: meta.issuer,
        client_id: auth.client_id,
        access_token: tok.access_token,
        ...(refresh ? { refresh_token: refresh } : {}),
        expires_at: Date.now() + Number(tok.expires_in ?? 3600) * 1000,
    };
    saveAuth();
}

/** OAuth 2.0 device authorization grant (RFC 8628); prints the sign-in link to stderr only. */
async function deviceFlow(meta) {
    if (deviceFlowUsed) throw new Error("Paper rejected the sign-in token and this process already signed in once; run the command again");
    deviceFlowUsed = true;
    const clientId = await ensureClient(meta);
    const form = new URLSearchParams({ client_id: clientId, scope: "openid offline_access", resource: PAPER_MCP });
    const da = await getJson(meta.device_authorization_endpoint, `device authorization: POST ${form.toString()}`, {
        method: "POST",
        headers: { "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" },
        body: form,
    });
    const url = da.verification_uri_complete ?? da.verification_uri;
    if (!da.device_code || !da.user_code || !url) throw new Error(`Paper device authorization returned an incomplete response: ${JSON.stringify(da).slice(0, 300)}`);
    process.stderr.write(`Sign in to Paper: ${url}  (code ${da.user_code})\n`);
    try { spawn("open", [url], { stdio: "ignore", detached: true }).on("error", () => {}).unref(); } catch {}
    let interval = Number(da.interval ?? 5);
    const deadline = Date.now() + Number(da.expires_in ?? 600) * 1000;
    for (;;) {
        if (Date.now() + interval * 1000 > deadline) throw new Error("Paper sign-in expired (device code timed out); run the command again");
        await sleep(interval * 1000);
        const poll = new URLSearchParams({ grant_type: DEVICE_GRANT, device_code: da.device_code, client_id: clientId, resource: PAPER_MCP });
        let res, text, j = null;
        try { res = await fetch(meta.token_endpoint, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" }, body: poll }); text = await res.text(); } catch (e) {
            throw new Error(`Paper token request failed: ${meta.token_endpoint}: ${e.cause?.message ?? e.message}`);
        }
        try { j = JSON.parse(text); } catch {}
        if (res.ok && j?.access_token) { storeTokens(meta, j); return; }
        const err = j?.error;
        if (err === "authorization_pending") continue;
        if (err === "slow_down") { interval = j?.interval != null ? Number(j.interval) : interval + 5; continue; }
        if (err === "expired_token") throw new Error("Paper sign-in expired (device code timed out); run the command again");
        if (err === "access_denied") throw new Error("Paper sign-in was denied");
        const desc = j?.error_description ? ` (${j.error_description})` : "";
        throw new Error(`Paper sign-in failed: POST ${meta.token_endpoint} → HTTP ${res.status} ${String(err ?? text).slice(0, 300)}${desc}`);
    }
}

async function refresh(meta) {
    const form = new URLSearchParams({ grant_type: "refresh_token", refresh_token: auth.refresh_token, client_id: auth.client_id, resource: PAPER_MCP });
    let res, text;
    try { res = await fetch(meta.token_endpoint, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" }, body: form }); text = await res.text(); } catch { return false; }
    let j = null;
    try { j = JSON.parse(text); } catch {}
    if (!res.ok || !j?.access_token) return false;
    storeTokens(meta, j);
    return true;
}

/** A usable access token: cached until 60 s before expiry, refreshed, else device flow. */
async function accessToken() {
    if (LOCAL) return null;
    if (tokenPromise) return tokenPromise;
    tokenPromise = (async () => {
        const a = loadAuth();
        if (a.access_token && a.expires_at && Date.now() < Number(a.expires_at) - 60_000) return a.access_token;
        const meta = await discover();
        if (a.refresh_token && a.client_id) {
            if (await refresh(meta)) return auth.access_token;
            delete a.access_token; delete a.refresh_token; delete a.expires_at;
            saveAuth();
        }
        await deviceFlow(meta);
        return auth.access_token;
    })().finally(() => { tokenPromise = null; });
    return tokenPromise;
}

/** A call got 401: drop the cached token and sign in again (device flow once per process). */
async function signInAgain() {
    if (tokenPromise) await tokenPromise.catch(() => {});
    const meta = await discover();
    auth = loadAuth();
    delete auth.access_token; delete auth.refresh_token; delete auth.expires_at;
    saveAuth();
    await deviceFlow(meta);
}

// ---------- MCP wire protocol ----------
let session = null; // mcp-session-id
let initPromise = null;
let protocolVersion = PROTOCOL_VERSION;
let nextId = 1;

async function rpc(method, params, isNotification = false) {
    let authRetried = false, sessionRetried = false;
    for (;;) {
        const headers = { "Content-Type": "application/json", Accept: "application/json, text/event-stream" };
        if (session) headers["mcp-session-id"] = session;
        if (method !== "initialize") headers["mcp-protocol-version"] = protocolVersion;
        if (!LOCAL) headers.Authorization = `Bearer ${await accessToken()}`;
        const body = isNotification ? { jsonrpc: "2.0", method, params } : { jsonrpc: "2.0", id: nextId++, method, params };
        let res;
        try { res = await fetch(PAPER_MCP, { method: "POST", headers, body: JSON.stringify(body) }); } catch (e) {
            throw new Error(`Paper MCP unreachable at ${PAPER_MCP}: ${e.cause?.message ?? e.message}`);
        }
        if (!LOCAL && res.status === 401 && !authRetried) {
            authRetried = true;
            await res.text().catch(() => {});
            await signInAgain();
            continue;
        }
        const sid = res.headers.get("mcp-session-id");
        if (sid) session = sid;
        if (!res.ok) {
            const text = await res.text().catch(() => "");
            if (res.status === 404 && !sessionRetried && method !== "initialize" && !method.startsWith("notifications/")) {
                sessionRetried = true;
                session = null;
                await initialize();
                continue;
            }
            throw new Error(`Paper ${method}: HTTP ${res.status}${text ? " " + text.slice(0, 300) : ""}`);
        }
        if (isNotification) { await res.text().catch(() => {}); return null; }
        const text = await res.text();
        const line = text.split("\n").filter((l) => l.startsWith("data:")).pop() ?? text;
        let msg;
        try { msg = JSON.parse(line.replace(/^data:\s*/, "")); } catch { throw new Error(`Paper ${method}: unreadable response: ${text.slice(0, 200)}`); }
        if (msg.error) {
            const m = String(msg.error.message ?? "");
            if (!sessionRetried && method !== "initialize" && !method.startsWith("notifications/") && /session/i.test(m) && /(expired|not found|invalid|unknown|terminated|closed)/i.test(m)) {
                sessionRetried = true;
                session = null;
                await initialize();
                continue;
            }
            throw new Error(`Paper ${method}: ${msg.error.message}`);
        }
        if (method === "initialize" && msg.result?.protocolVersion) protocolVersion = msg.result.protocolVersion;
        return msg.result;
    }
}

async function initialize() {
    if (session || initPromise) return initPromise ?? undefined;
    initPromise = (async () => {
        await rpc("initialize", { protocolVersion: PROTOCOL_VERSION, capabilities: {}, clientInfo: { name: CLIENT_NAME, version: "1" } });
        await rpc("notifications/initialized", {}, true);
    })().finally(() => { initPromise = null; });
    return initPromise;
}

/** Call a Paper MCP tool; returns the raw result `{ content, isError }`. */
export async function callTool(name, args) {
    await initialize();
    let r, texts;
    for (let attempt = 0; ; attempt++) {
        r = await rpc("tools/call", { name, arguments: args });
        texts = (r.content ?? []).filter((c) => c.type === "text").map((c) => c.text);
        // Paper answers "taking longer than expected" while it digests a large write; reads are safe to repeat.
        if (r.isError && name.startsWith("get_") && attempt < 12 && texts.some((t) => /taking longer than expected/i.test(t))) { await sleep(10_000); continue; }
        break;
    }
    return r;
}
