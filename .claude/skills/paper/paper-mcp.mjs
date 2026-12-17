// The skill's one Paper MCP client. Remote (`https://mcp.paper.design`) by default, with OAuth
// authorization-code + PKCE sign-in (loopback redirect, browser opened) cached under
// `${XDG_CONFIG_HOME:-~/.config}/paper-skill/auth.json`; `PAPER_MCP=local` talks to Paper
// desktop's local endpoint (http://127.0.0.1:29979/mcp) with no auth.
// Node built-ins and global fetch only.
import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { chmodSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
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
const CALLBACK_PATH = "/callback";
const SIGN_IN_TIMEOUT_MS = 5 * 60_000;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const b64u = (buf) => buf.toString("base64url");

// ---------- auth (remote only) ----------
let auth = null; // { issuer, client_id, redirect_uri, access_token, refresh_token, expires_at (ms) }
let authLoaded = false;
let authMeta = null; // authorization server metadata, discovered once per process
let tokenPromise = null; // one token acquisition at a time
let signInUsed = false; // the interactive sign-in runs at most once per process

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
    for (const k of ["authorization_endpoint", "token_endpoint"]) if (!meta[k]) throw new Error(`Paper authorization server metadata lacks ${k}`);
    authMeta = meta;
    return meta;
}

/** Dynamic client registration (public client, authorization_code + refresh_token), bound to `redirectUri`. */
async function registerClient(meta, redirectUri) {
    if (!meta.registration_endpoint) throw new Error("Paper authorization server offers no registration_endpoint");
    const body = {
        client_name: CLIENT_NAME,
        redirect_uris: [redirectUri],
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        token_endpoint_auth_method: "none",
    };
    const reg = await getJson(meta.registration_endpoint, `client registration: POST ${JSON.stringify(body)}`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json" },
        body: JSON.stringify(body),
    });
    if (!reg.client_id) throw new Error(`Paper client registration returned no client_id: ${JSON.stringify(reg).slice(0, 300)}`);
    return reg.client_id;
}

function listenLoopback(port) {
    const server = createServer();
    return new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(port, "127.0.0.1", () => { server.off("error", reject); resolve(server); });
    });
}

/** Bind the loopback callback server: reuse the saved client's redirect port if free, else a fresh port and client. */
async function prepareRedirect(meta) {
    loadAuth();
    let server = null;
    let redirectUri = null;
    let clientId = null;
    if (auth.client_id && auth.issuer === meta.issuer && typeof auth.redirect_uri === "string") {
        let saved = null;
        try { saved = new URL(auth.redirect_uri); } catch {}
        if (saved && saved.protocol === "http:" && saved.hostname === "127.0.0.1" && saved.pathname === CALLBACK_PATH && Number(saved.port) > 0) {
            try {
                server = await listenLoopback(Number(saved.port));
                redirectUri = `http://127.0.0.1:${server.address().port}${CALLBACK_PATH}`;
                clientId = auth.client_id;
            } catch {
                server = null; // port busy (or unusable): register a new client on a free port
            }
        }
    }
    if (!server) {
        server = await listenLoopback(0);
        redirectUri = `http://127.0.0.1:${server.address().port}${CALLBACK_PATH}`;
        try {
            clientId = await registerClient(meta, redirectUri);
        } catch (e) {
            server.close();
            throw e;
        }
        auth = { issuer: meta.issuer, client_id: clientId, redirect_uri: redirectUri };
        saveAuth();
    }
    return { server, redirectUri, clientId };
}

function storeTokens(meta, tok) {
    const refresh = tok.refresh_token ?? auth.refresh_token;
    auth = {
        issuer: meta.issuer,
        client_id: auth.client_id,
        ...(auth.redirect_uri ? { redirect_uri: auth.redirect_uri } : {}),
        access_token: tok.access_token,
        ...(refresh ? { refresh_token: refresh } : {}),
        expires_at: Date.now() + Number(tok.expires_in ?? 3600) * 1000,
    };
    saveAuth();
}

/** OAuth 2.0 authorization code + PKCE (S256) on a loopback redirect; prints the sign-in link to stderr only. */
async function signIn(meta) {
    if (signInUsed) throw new Error("Paper rejected the sign-in token and this process already signed in once; run the command again");
    signInUsed = true;
    const { server, redirectUri, clientId } = await prepareRedirect(meta);
    const verifier = b64u(randomBytes(32));
    const state = b64u(randomBytes(16));
    const url = new URL(meta.authorization_endpoint);
    const params = {
        response_type: "code",
        client_id: clientId,
        redirect_uri: redirectUri,
        code_challenge: b64u(createHash("sha256").update(verifier).digest()),
        code_challenge_method: "S256",
        scope: "openid offline_access",
        state,
        resource: PAPER_MCP,
    };
    for (const [k, v] of Object.entries(params)) url.searchParams.set(k, v);
    let code;
    try {
        code = await new Promise((resolve, reject) => {
            const timer = setTimeout(() => finish(reject, new Error("Paper sign-in timed out after 5 minutes waiting for the browser callback; run the command again")), SIGN_IN_TIMEOUT_MS);
            function finish(fn, value) {
                clearTimeout(timer);
                server.off("request", onRequest);
                fn(value);
            }
            function onRequest(req, res) {
                const reply = (status, body) => {
                    res.writeHead(status, { "Content-Type": "text/plain; charset=utf-8" });
                    res.end(body);
                };
                const reqUrl = new URL(req.url, redirectUri);
                if (reqUrl.pathname !== CALLBACK_PATH) return reply(404, "Not found");
                const q = reqUrl.searchParams;
                if (q.get("state") !== state) {
                    reply(400, "Paper sign-in failed: state mismatch. Return to the terminal and run the command again.");
                    return finish(reject, new Error("Paper sign-in failed: callback state did not match"));
                }
                if (q.get("error")) {
                    const desc = q.get("error_description") ? ` (${q.get("error_description")})` : "";
                    reply(400, `Paper sign-in failed: ${q.get("error")}${desc}`);
                    return finish(reject, new Error(`Paper sign-in failed: ${q.get("error")}${desc}`));
                }
                const c = q.get("code");
                if (!c) {
                    reply(400, "Paper sign-in failed: callback carried no code.");
                    return finish(reject, new Error("Paper sign-in failed: callback carried no code"));
                }
                reply(200, "Signed in to Paper. You can close this tab.");
                finish(resolve, c);
            }
            server.on("request", onRequest);
            process.stderr.write(`Sign in to Paper: ${url.href}\n`);
            try { spawn("open", [url.href], { stdio: "ignore", detached: true }).on("error", () => {}).unref(); } catch {}
        });
    } finally {
        server.close();
        server.closeAllConnections?.();
    }
    const form = new URLSearchParams({ grant_type: "authorization_code", code, redirect_uri: redirectUri, client_id: clientId, code_verifier: verifier, resource: PAPER_MCP });
    const tok = await getJson(meta.token_endpoint, "sign-in token exchange", {
        method: "POST",
        headers: { "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" },
        body: form,
    });
    if (!tok.access_token) throw new Error(`Paper sign-in token response had no access_token: ${JSON.stringify(tok).slice(0, 300)}`);
    storeTokens(meta, tok);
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

/** A usable access token: cached until 60 s before expiry, refreshed, else browser sign-in. */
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
        await signIn(meta);
        return auth.access_token;
    })().finally(() => { tokenPromise = null; });
    return tokenPromise;
}

/** A call got 401: drop the cached token and sign in again (interactive sign-in once per process). */
async function signInAgain() {
    if (tokenPromise) await tokenPromise.catch(() => {});
    const meta = await discover();
    auth = loadAuth();
    delete auth.access_token; delete auth.refresh_token; delete auth.expires_at;
    saveAuth();
    await signIn(meta);
}

// ---------- MCP wire protocol ----------
let session = null; // mcp-session-id, when the server gives one
let initialized = false; // initialize + notifications/initialized have succeeded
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
                initialized = false;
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
                initialized = false;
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
    if (initialized || initPromise) return initPromise ?? undefined;
    initPromise = (async () => {
        await rpc("initialize", { protocolVersion: PROTOCOL_VERSION, capabilities: {}, clientInfo: { name: CLIENT_NAME, version: "1" } });
        await rpc("notifications/initialized", {}, true);
        initialized = true;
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
