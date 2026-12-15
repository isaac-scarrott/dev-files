import assert from "node:assert/strict"
import { mkdtemp, readFile, writeFile } from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import { test } from "node:test"
import { detectProviderCooldown, detectTransientFailure, detectUsageLimit } from "./detect.js"
import { DEFAULTS, parseOptions, type Options } from "./options.js"
import { createLog, Samples } from "./diag.js"
import { acquireUsage, createUsageSource } from "./hub.js"
import { resetShared } from "./registry.js"
import { emptyState, Resumer, stateKey, type Clock, type Host } from "./resume.js"
import type { Outgoing } from "./notify.js"
import { normalize } from "../../native-ui/src/notify-contract.js"
import { Toggles } from "./toggles.js"
import { fake } from "../../test-utils/fake.js"
import { availability, MIN_INTERVAL_MS, type Reading } from "./usage.js"

const T0 = Date.UTC(2026, 9, 31, 12, 0, 0)
const MIN = 60_000
const HOUR = 3_600_000
const iso = (ms: number) => new Date(ms).toISOString()
const limitError = (resetsAt?: number, kind = "five hour") => ({
  type: "unknown",
  message: `Claude Code subscription limit reached (${kind}).${resetsAt ? ` Resets at ${iso(resetsAt)}.` : ""}`,
})

type Body = { five_hour?: { utilization: number; resets_at: string } | null; seven_day?: { utilization: number; resets_at: string } | null }
const win = (utilization: number, resetsAt: number) => ({ utilization, resets_at: iso(resetsAt) })

interface Env {
  clock: Clock & { t: number }
  host: Host
  prompts: Array<Record<string, any>>
  notices: string[]
  /** What the resumer told the user (the server emits these as the `notify` event). */
  told: Outgoing[]
  sessions: Map<string, Record<string, any>>
  storage: Map<string, unknown>
  /** token-name -> usage body or HTTP status */
  usage: Map<string, Body | number>
  fetches: string[]
  options: Options
  make(directory?: string): Promise<Resumer>
  authDir: string
  toggles: Toggles
  logs: string[]
  sampleDir: string
}

async function env(accounts: Record<string, Body | number>, overrides: Partial<Options> = {}): Promise<Env> {
  resetShared()
  const authDir = await mkdtemp(path.join(os.tmpdir(), "usage-resume-"))
  const usage = new Map(Object.entries(accounts))
  for (const name of Object.keys(accounts)) {
    await writeFile(path.join(authDir, `claude-${name}.json`), JSON.stringify({ access_token: `tok-${name}`, email: `${name}@x.test` }))
  }
  const clock = { t: T0, now: () => clock.t, sleep: async () => {} }
  const sessions = new Map<string, Record<string, any>>()
  const prompts: Array<Record<string, any>> = []
  const notices: string[] = []
  const told: Outgoing[] = []
  const storage = new Map<string, unknown>()
  const fetches: string[] = []
  const host = fake<Host>({
    session: {
      get: async ({ sessionID }: { sessionID: string }) => {
        const s = sessions.get(sessionID)
        if (!s) throw new Error("not found")
        return s
      },
      prompt: async (input: Record<string, any>) => {
        prompts.push(input)
        return { id: "inbox_1" }
      },
      synthetic: async (input: Record<string, any>) => {
        notices.push(input.text)
        return { id: "inbox_2" }
      },
    },
    storage: {
      get: async (key: string) => storage.get(key),
      set: async (key: string, value: unknown) => void storage.set(key, JSON.parse(JSON.stringify(value))),
      remove: async (key: string) => void storage.delete(key),
    },
  })
  const sampleDir = path.join(authDir, "samples")
  const logs: string[] = []
  const options: Options = { ...DEFAULTS, authDir, snapshotPath: "", staggerMs: 0, sampleDir, ...overrides }
  const toggles = new Toggles(host.storage, () => clock.now())
  const fakeFetch = (async (_url: string, init: { headers: Record<string, string> }) => {
    const name = init.headers.Authorization.replace("Bearer tok-", "")
    fetches.push(name)
    const body = usage.get(name)
    if (typeof body === "number") return new Response("{}", { status: body })
    return new Response(JSON.stringify(body), { status: 200 })
  }) as unknown as typeof fetch
  const out: Env = {
    clock, host, prompts, notices, told, sessions, storage, usage, fetches, options, authDir, toggles, logs, sampleDir,
    make: async (directory = "/work") => {
      const resumer = await Resumer.create(
        host,
        out.options,
        clock,
        await createUsageSource(host.storage, { now: () => clock.now(), random: () => 0, fetch: fakeFetch, authDir: out.options.authDir, snapshotPath: out.options.snapshotPath }),
        toggles,
        new Samples({ dir: sampleDir, now: () => clock.now(), log: () => {} }),
        directory,
        (m) => void logs.push(m),
      )
      resumer.notify = (notification) => void told.push(notification)
      return resumer
    },
  }
  return out
}

/** A session whose run failed at `at`. */
function stalled(e: Env, id: string, at: number, extra: Record<string, any> = {}, optIn = true) {
  if (optIn) e.storage.set(`toggle/session/${id}`, { enabled: true })
  e.sessions.set(id, { id, outcome: "failed", location: { directory: "/work" }, time: { created: at - HOUR, busy: at - MIN, idle: at }, ...extra })
}

const bothFree = { five_hour: win(10, T0 + 5 * HOUR), seven_day: win(20, T0 + 100 * HOUR) }

test("detects the Claude Agent provider's limit message and reads its reset time", () => {
  const at = T0
  const found = detectUsageLimit(limitError(T0 + 2 * HOUR), at)
  assert.equal(found?.kind, "five hour")
  assert.equal(found?.resetsAt, T0 + 2 * HOUR)
  assert.equal(detectUsageLimit(limitError(undefined, "seven day"), at)?.resetsAt, undefined)
  assert.equal(detectUsageLimit({ message: "You've hit your limit · resets 2pm" }, at) !== undefined, true)
})

test("detects a 429 body with a reset and falls back to retryAfterMs", () => {
  const body = JSON.stringify({ error: { message: "usage limit reached", resets_at: iso(T0 + HOUR) } })
  assert.equal(detectUsageLimit({ type: "provider.rate-limit", status: 429, message: "x", response: { body } }, T0)?.resetsAt, T0 + HOUR)
  const retry = detectUsageLimit({ type: "unknown", message: "Claude Code subscription limit reached.", retryAfterMs: 90 * MIN }, T0)
  assert.equal(retry?.resetsAt, T0 + 90 * MIN)
})

test("ignores other failures and OpenCode's own limits", () => {
  assert.equal(detectUsageLimit({ type: "provider.go-limit", message: "OpenCode Go usage limit reached." }, T0), undefined)
  assert.equal(detectUsageLimit({ type: "provider.free-limit", message: "Free usage limit reached." }, T0), undefined)
  assert.equal(detectUsageLimit({ type: "provider.rate-limit", status: 429, message: "slow down", response: { body: "{}" } }, T0), undefined)
  assert.equal(detectUsageLimit({ type: "provider.auth", message: "Run `claude auth login`" }, T0), undefined)
  assert.equal(detectUsageLimit(undefined, T0), undefined)
})

// The strings are real session errors from 2026-11-13 16:30-16:50 UTC (and 2026-11-15 for the 503), ids removed.
test("transient provider failures are recognised from the real error strings; 4xx, auth and limits are not", () => {
  const transient = [
    { type: "provider.internal", message: "Anthropic returned HTTP 500. Claude Code exhausted its retries. Try again shortly." },
    { type: "provider.internal", message: "Anthropic returned HTTP 503. Claude Code exhausted its retries. Try again shortly." },
    { type: "provider.unknown", message: "Request timed out" },
    { type: "provider.transport", message: "ECONNREFUSED: Unable to connect. Is the computer able to access the url?" },
    { type: "provider.transport", message: "Can't reach opencode.ai. Check the network connection. (getaddrinfo ENOTFOUND opencode.ai)" },
    { type: "provider.unknown", message: "The model is overloaded. Try again later." },
    { type: "unknown", status: 502, message: "" },
    { type: "provider.internal", message: "upstream hiccup" },
  ]
  for (const error of transient) assert.ok(detectTransientFailure(error), JSON.stringify(error))

  const permanent = [
    { type: "provider.internal", message: "Anthropic returned HTTP 400. Bad request." },
    { type: "provider.unknown", status: 400, message: "Anthropic returned HTTP 500." },
    { type: "provider.auth", message: "Run `claude auth login`" },
    { type: "provider.rate-limit", status: 429, message: "slow down" },
    { type: "provider.rate-limit", message: "All credentials for model claude-opus-5-5 are cooling down" },
    { type: "provider.go-limit", message: "Opencode Go usage limit reached." },
    { type: "unknown", message: "invalid request: unknown model" },
    undefined,
  ]
  for (const error of permanent) assert.equal(detectTransientFailure(error), undefined, JSON.stringify(error))
})

test("a cliproxy cooldown is a wall with no stated reset, and only for Claude", () => {
  const cooling = { type: "provider.rate-limit", message: "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 are cooling down (last error: rate_limit_error: This request would exceed your account's rate limit. Please try again later.)" }
  assert.deepEqual(detectProviderCooldown(cooling), { kind: "cooldown" })
  assert.equal(detectUsageLimit(cooling, T0), undefined, "the retry hook leaves it to OpenCode")
  assert.equal(detectProviderCooldown({ ...cooling, message: "All credentials for model gpt-5.5 are cooling down" }), undefined)
  assert.equal(detectProviderCooldown({ type: "provider.auth", message: cooling.message }), undefined)
})

test("a cooldown resumes on the usage reading, once the margin has passed", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  const cooling = { type: "provider.rate-limit", message: "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 are cooling down" }
  await r.onFailed("ses_1", cooling, T0)
  assert.equal(r.waiting()[0]!.kind, "cooldown")
  assert.equal(r.waiting()[0]!.dueAt, T0 + DEFAULTS.marginMs)
  assert.match(e.notices[0]!, /Resumes automatically at/)

  e.clock.t = T0 + DEFAULTS.marginMs
  await r.tick()
  assert.equal(e.prompts.length, 1)
  assert.equal(e.prompts[0]!.text, "Continue.")
})

test("a reset implausibly far away is not trusted", () => {
  assert.equal(detectUsageLimit(limitError(T0 + 30 * 86_400_000), T0)?.resetsAt, undefined)
})

test("availability: an account is back only when all its exhausted windows reset; the earliest account wins", () => {
  const readings: Reading[] = [
    { id: "a", fiveHour: { utilization: 100, resetsAt: T0 + 2 * HOUR }, sevenDay: { utilization: 100, resetsAt: T0 + 50 * HOUR }, fetchedAt: T0 },
    { id: "b", fiveHour: { utilization: 100, resetsAt: T0 + 3 * HOUR }, sevenDay: { utilization: 40 }, fetchedAt: T0 },
    { id: "c", sevenDay: { utilization: 100, resetsAt: T0 + 30 * HOUR }, fetchedAt: T0 },
  ]
  const a = availability(readings, T0, T0)
  assert.equal(a.free, false)
  assert.equal(a.earliestReset, T0 + 3 * HOUR)
  assert.equal(availability([...readings, { id: "d", fiveHour: { utilization: 99 }, fetchedAt: T0 }], T0, T0).free, true)
})

test("availability: a reading older than the stall cannot prove usage is free, and a passed reset needs a refresh", () => {
  assert.deepEqual(availability([{ id: "a", fiveHour: { utilization: 5 }, fetchedAt: T0 - MIN }], T0, T0), { free: false, earliestReset: undefined, needsRefresh: true })
  const past = availability([{ id: "a", fiveHour: { utilization: 100, resetsAt: T0 - 1 }, fetchedAt: T0 - HOUR }], T0, T0)
  assert.equal(past.needsRefresh, true)
})

test("waits for the earliest account reset across accounts, not the error's later one", async () => {
  const e = await env({
    a: { five_hour: win(100, T0 + 2 * HOUR), seven_day: win(30, T0 + 90 * HOUR) },
    b: { five_hour: win(100, T0 + 3 * HOUR), seven_day: win(100, T0 + 40 * HOUR) },
    c: { five_hour: win(20, T0 + 4 * HOUR), seven_day: win(100, T0 + 80 * HOUR) },
  })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + 4 * HOUR), T0)
  assert.equal(r.waiting()[0]!.dueAt, T0 + 2 * HOUR + DEFAULTS.marginMs)
  assert.match(e.notices[0]!, /Resumes automatically at/)
})

test("uses the error's reset when no account data is available", async () => {
  const e = await env({ a: 401 })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + 2 * HOUR), T0)
  assert.equal(r.waiting()[0]!.dueAt >= T0 + 2 * HOUR + DEFAULTS.marginMs, true)
})

test("adds the margin and re-verifies: still limited after the reset reschedules, then resumes once free", async () => {
  const e = await env({ a: { five_hour: win(100, T0 + HOUR), seven_day: win(10, T0 + 99 * HOUR) } })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + HOUR), T0)
  assert.equal(r.waiting()[0]!.dueAt, T0 + HOUR + DEFAULTS.marginMs)

  // Just before the margin ends nothing happens.
  e.clock.t = T0 + HOUR + DEFAULTS.marginMs - 1
  await r.tick()
  assert.equal(e.prompts.length, 0)

  // The reset time passed but Anthropic still reports 100% with a later reset: reschedule, do not resume.
  e.usage.set("a", { five_hour: win(100, T0 + 2 * HOUR), seven_day: win(10, T0 + 99 * HOUR) })
  e.clock.t = T0 + HOUR + DEFAULTS.marginMs
  await r.tick()
  assert.equal(e.prompts.length, 0)
  assert.equal(r.waiting()[0]!.dueAt, T0 + 2 * HOUR + DEFAULTS.marginMs)

  e.usage.set("a", bothFree)
  e.clock.t = T0 + 2 * HOUR + DEFAULTS.marginMs
  await r.tick()
  assert.equal(e.prompts.length, 1)
  assert.deepEqual({ ...e.prompts[0] }, { sessionID: "ses_1", text: "Continue.", delivery: "queue" })
  assert.equal(r.waiting().length, 0)
})

test("resumes as soon as any account is free, even when the error's own account is not", async () => {
  const e = await env({
    a: { five_hour: win(100, T0 + 4 * HOUR), seven_day: win(10, T0 + 99 * HOUR) },
    b: { five_hour: win(100, T0 + 10 * MIN), seven_day: win(10, T0 + 99 * HOUR) },
  })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + 4 * HOUR), T0)
  assert.equal(r.waiting()[0]!.dueAt, T0 + 10 * MIN + DEFAULTS.marginMs)
  e.usage.set("b", bothFree)
  e.clock.t = T0 + 10 * MIN + DEFAULTS.marginMs
  await r.tick()
  assert.equal(e.prompts.length, 1)
})

test("does not resume a session the user touched, archived, deleted or that finished otherwise", async () => {
  const e = await env({ a: bothFree })
  const r = await e.make()
  const cases: Array<[string, Record<string, any> | undefined]> = [
    ["touched", { time: { busy: T0 + 30 * MIN, idle: T0 + 31 * MIN } }],
    ["running", { time: { busy: T0 + 30 * MIN } }],
    ["archived", { time: { busy: T0 - MIN, idle: T0, archived: T0 + MIN } }],
    ["done", { outcome: "succeeded", time: { busy: T0 - MIN, idle: T0 } }],
    ["deleted", undefined],
  ]
  for (const [id] of cases) {
    stalled(e, id, T0)
    await r.onFailed(id, limitError(T0 + MIN), T0)
  }
  assert.equal(r.waiting().length, cases.length)
  for (const [id, change] of cases) {
    if (change) e.sessions.set(id, { id, outcome: "failed", location: { directory: "/work" }, ...change, time: { created: T0 - HOUR, ...change.time } })
    else e.sessions.delete(id)
  }
  e.clock.t = T0 + 2 * HOUR
  await r.tick()
  assert.equal(e.prompts.length, 0)
  assert.equal(r.waiting().length, 0)
})

test("a user message or a new run while waiting cancels the wait", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  await r.onSettled("ses_1")
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.equal(e.prompts.length, 0)
})

test("skips archived sessions at the stall and never resumes subagent sessions, even toggled on", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "child", T0, { parentID: "ses_p" })
  stalled(e, "old", T0, { time: { archived: T0 - HOUR } })
  const r = await e.make()
  await r.onFailed("child", limitError(T0 + MIN), T0)
  await r.onFailed("old", limitError(T0 + MIN), T0)
  assert.equal(r.waiting().length, 0)
  assert.equal(e.logs.some((l) => l.includes("child: not resuming: subagent")), true)
})

test("ignores errors that are not usage limits", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", { type: "provider.timeout", message: "timed out" }, T0)
  assert.equal(r.waiting().length, 0)
  assert.equal(e.notices.length, 0)
})

test("no loops: resumes at most maxAttempts times, with growing backoff, and a success resets the count", async () => {
  const e = await env({ a: bothFree }, { maxAttempts: 2 })
  const r = await e.make()
  let at = T0
  const stall = async () => {
    stalled(e, "ses_1", at)
    await r.onFailed("ses_1", limitError(at + MIN), at)
  }
  await stall()
  const first = r.waiting()[0]!
  assert.equal(first.notBefore, at + DEFAULTS.marginMs)
  e.clock.t = at + HOUR
  await r.tick()
  assert.equal(e.prompts.length, 1)

  // The resumed run hits the limit again: backoff applies to the second wait.
  at = e.clock.t
  await stall()
  assert.equal(r.waiting()[0]!.notBefore, at + DEFAULTS.marginMs + DEFAULTS.retryBackoffMs)
  e.clock.t = at + HOUR
  await r.tick()
  assert.equal(e.prompts.length, 2)

  // Third failure: capped.
  at = e.clock.t
  await stall()
  assert.equal(r.waiting().length, 0)
  e.clock.t = at + 10 * HOUR
  await r.tick()
  assert.equal(e.prompts.length, 2)
  assert.match(e.notices.at(-1)!, /Not resuming automatically/)

  await r.onSettled("ses_1", true)
  assert.equal(r.attempts("ses_1"), undefined)
})

test("a failed prompt keeps the session waiting and still counts toward the cap", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  ;(e.host.session as any).prompt = async () => {
    throw new Error("server down")
  }
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.equal(r.waiting().length, 1)
  assert.equal(r.attempts("ses_1")?.count, 1)
  assert.equal(r.waiting()[0]!.dueAt, T0 + HOUR + DEFAULTS.retryBackoffMs)
})

// --- transient provider failures ---

const transient500 = { type: "provider.internal", message: "Anthropic returned HTTP 500. Claude Code exhausted its retries. Try again shortly." }

test("a transient provider error resumes a top-level session with no opt-in, after 2 minutes and no usage poll", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  await r.onFailed("ses_1", transient500, T0)
  const waiting = r.waiting()[0]!
  assert.equal(waiting.mode, "transient")
  assert.equal(waiting.dueAt, T0 + 2 * MIN)
  assert.equal(e.fetches.length, 0, "the usage endpoint says nothing about a provider error")
  assert.equal(e.notices.length, 0, "the failed run already told the user")

  e.clock.t = T0 + 2 * MIN - 1
  await r.tick()
  assert.equal(e.prompts.length, 0)
  e.clock.t = T0 + 2 * MIN
  await r.tick()
  assert.deepEqual(e.prompts[0], { sessionID: "ses_1", text: "Continue.", delivery: "queue" })

  const log = e.logs.join("\n")
  assert.match(log, /transient provider error \(http\); retrying automatically/)
  assert.match(log, /scheduled first check at 2026-10-31T12:02:00.000Z \(transient provider error, retry 1\/3 in 120s\)/)
  assert.match(log, /resumed \(after a transient provider error\)/)
})

test("transient retries back off 2, 10, then 30 minutes, give up after 3 resumes, and a completed run resets the count", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  const fail = async (at: number) => {
    stalled(e, "ses_1", at, {}, false)
    await r.onFailed("ses_1", transient500, at)
  }

  await fail(T0)
  for (const [i, delay] of [2 * MIN, 10 * MIN, 30 * MIN].entries()) {
    assert.equal(r.waiting()[0]!.dueAt, e.clock.t + delay, `retry ${i + 1} waits ${delay / MIN} min`)
    e.clock.t += delay
    await r.tick()
    assert.equal(e.prompts.length, i + 1)
    if (i < 2) await fail(e.clock.t)
  }

  // Fourth failure, after three resumes without a completed run: give up and say so.
  await fail(e.clock.t)
  assert.equal(r.waiting().length, 0)
  assert.equal(e.prompts.length, 3)
  assert.equal(e.told.at(-1)!.kind, "error")
  assert.equal(e.told.at(-1)!.title, "Provider error again, not resuming")
  assert.equal(e.told.at(-1)!.key, "usage-resume:giveup:ses_1")
  assert.match(e.notices.at(-1)!, /Provider error again after 3 automatic resumes/)
  e.clock.t += HOUR
  await r.tick()
  assert.equal(e.prompts.length, 3)

  // A completed run clears the count: the next failure waits 2 minutes again.
  await r.onSettled("ses_1", true)
  await fail(e.clock.t)
  assert.equal(r.waiting()[0]!.dueAt, e.clock.t + 2 * MIN)
})

test("transient retry never touches a subagent, and transientRetry false turns it off", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "child", T0, { parentID: "ses_p" }, false)
  const r = await e.make()
  await r.onFailed("child", transient500, T0)
  assert.equal(r.waiting().length, 0)
  assert.ok(e.logs.some((l) => /child: not resuming: subagent/.test(l)))

  const off = await env({ a: bothFree }, { transientRetry: false })
  stalled(off, "ses_1", T0, {}, false)
  const quiet = await off.make()
  await quiet.onFailed("ses_1", transient500, T0)
  assert.equal(quiet.waiting().length, 0)
  assert.equal(off.logs.some((l) => /transient provider error/.test(l)), false)
})

test("the waiting state survives a restart", async () => {
  const e = await env({ a: { five_hour: win(100, T0 + 2 * HOUR), seven_day: win(10, T0 + 99 * HOUR) } })
  stalled(e, "ses_1", T0)
  const before = await e.make()
  await before.onFailed("ses_1", limitError(T0 + 2 * HOUR), T0)
  const due = before.waiting()[0]!.dueAt

  const after = await e.make()
  assert.equal(after.waiting().length, 1)
  assert.equal(after.waiting()[0]!.dueAt, due)
  e.usage.set("a", bothFree)
  e.clock.t = due
  await after.tick()
  assert.equal(e.prompts.length, 1)
})

test("sleep: a clock that jumps hours past the due time is caught up by the next tick", async () => {
  const e = await env({ a: { five_hour: win(100, T0 + 2 * HOUR), seven_day: win(10, T0 + 99 * HOUR) } })
  stalled(e, "ses_1", T0)
  stalled(e, "ses_2", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + 2 * HOUR), T0)
  await r.onFailed("ses_2", limitError(T0 + 2 * HOUR), T0)
  e.usage.set("a", bothFree)
  // No ticks while the laptop sleeps; then the first tick after wake does everything due.
  e.clock.t = T0 + 9 * HOUR
  await r.tick()
  assert.deepEqual(e.prompts.map((p) => p.sessionID).sort(), ["ses_1", "ses_2"])
})

test("usage endpoint: five-minute floor, 429 backoff doubles, never hammered", async () => {
  const e = await env({ a: 429 })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + 10 * HOUR), T0)
  assert.equal(e.fetches.length, 1)
  // Many ticks inside the backoff window make no requests.
  for (let i = 1; i <= 8; i++) {
    e.clock.t = T0 + i * 30_000
    await r.tick()
  }
  assert.equal(e.fetches.length, 1)
  e.clock.t = T0 + MIN_INTERVAL_MS + 1
  await (r as any).evaluate(r.waiting()[0])
  assert.equal(e.fetches.length, 2)
  await (r as any).evaluate(r.waiting()[0])
  assert.equal(e.fetches.length, 2)
  const schedule = (e.storage.get("usage/v1") as any).schedules["claude-a.json"]
  assert.equal(schedule.backoff, 2 * MIN_INTERVAL_MS)
})

test("reuses the notch app's snapshot instead of polling when it is fresh", async () => {
  const e = await env({ a: 500 })
  const REF = 978_307_200_000
  const sec = (ms: number) => (ms - REF) / 1000
  const snapshotPath = path.join(e.authDir, "snapshot.json")
  await writeFile(
    snapshotPath,
    JSON.stringify({ schedules: {}, accounts: [{ id: "claude-a.json", fetchedAt: sec(T0 + MIN), fiveHour: { utilization: 100, resetsAt: sec(T0 + 2 * HOUR) } }] }),
  )
  e.options = { ...e.options, snapshotPath }
  stalled(e, "ses_1", T0)
  const r = await e.make()
  e.clock.t = T0 + 2 * MIN
  await r.onFailed("ses_1", limitError(), T0 + 2 * MIN)
  assert.equal(e.fetches.length, 0)
  assert.equal(r.waiting()[0]!.dueAt, T0 + 2 * HOUR + DEFAULTS.marginMs)
})

test("an overage rejection waits for the error's reset only", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + 3 * HOUR, "overage"), T0)
  assert.equal(r.waiting()[0]!.dueAt, T0 + 3 * HOUR + DEFAULTS.marginMs)
  e.clock.t = T0 + 3 * HOUR + DEFAULTS.marginMs
  await r.tick()
  assert.equal(e.prompts.length, 1)
})

test("reset passed but usage cannot be read: resumes unverified after two checks, never earlier", async () => {
  const e = await env({ a: 500 })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + HOUR), T0)
  e.clock.t = T0 + HOUR + DEFAULTS.marginMs
  await r.tick()
  assert.equal(e.prompts.length, 0)
  e.clock.t = r.waiting()[0]!.dueAt
  await r.tick()
  assert.equal(e.prompts.length, 1)
})

test("notices can be turned off and the prompt text is configurable", async () => {
  const e = await env({ a: bothFree }, { notices: false, prompt: "Carry on." })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  assert.equal(e.notices.length, 0)
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.equal(e.prompts[0]!.text, "Carry on.")
})

test("options validate", () => {
  assert.equal(parseOptions({}).prompt, "Continue.")
  assert.equal(parseOptions({ marginSeconds: 5 }).marginMs, 5000)
  assert.equal(parseOptions({ maxWaitHours: 2 }).maxWaitMs, 2 * HOUR)
  assert.equal(parseOptions({}).transientRetry, true)
  assert.deepEqual(parseOptions({}).transientBackoffMs, [2 * MIN, 10 * MIN, 30 * MIN])
  assert.equal(parseOptions({ transientRetry: false }).transientRetry, false)
  assert.deepEqual(parseOptions({ transientBackoffSeconds: [1, 2] }).transientBackoffMs, [1000, 2000])
  assert.throws(() => parseOptions({ maxAttempts: 0 }))
  assert.throws(() => parseOptions({ prompt: " " }))
  assert.throws(() => parseOptions({ transientBackoffSeconds: [] }))
  assert.throws(() => parseOptions({ transientBackoffSeconds: "120" }))
})

// --- opt-in toggles and diagnostics ---

test("auto-resume is off by default: a session nobody opted in is detected, logged and skipped", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  assert.equal(r.waiting().length, 0)
  assert.equal(e.notices.length, 0)
  assert.equal(e.logs.some((l) => /usage limit detected kind=five hour/.test(l)), true)
  assert.equal(e.logs.some((l) => /ses_1: not resuming: toggle off/.test(l)), true)
  e.clock.t = T0 + 5 * HOUR
  await r.tick()
  assert.equal(e.prompts.length, 0)
})

test("only toggled sessions are resumed", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "on", T0)
  stalled(e, "off", T0, {}, false)
  stalled(e, "explicit_off", T0, {}, false)
  await e.toggles.set("explicit_off", false)
  const r = await e.make()
  for (const id of ["on", "off", "explicit_off"]) await r.onFailed(id, limitError(T0 + MIN), T0)
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.deepEqual(e.prompts.map((p) => p.sessionID), ["on"])
})

test("global default on: a session created while it is on starts on; the session's own choice overrides either way", async () => {
  const e = await env({ a: bothFree })
  const t = e.toggles
  assert.equal((await t.default()).enabled, false)
  await t.seed("before")
  assert.equal(await t.own("before"), undefined)

  e.clock.t = T0 + 1000
  await t.setDefault(true)
  await t.seed("created_on")
  assert.equal(await t.own("created_on"), true)
  assert.equal((await t.effective("created_on", true, T0 + 2000)).on, true)
  // A session that existed before the default was turned on is unaffected.
  assert.equal((await t.effective("before", true, T0)).on, false)
  // Per-session override wins over the default.
  await t.set("created_on", false)
  assert.equal((await t.effective("created_on", true, T0 + 2000)).on, false)
  // Seeding again never undoes a choice.
  await t.seed("created_on")
  assert.equal(await t.own("created_on"), false)

  // Turning the default off leaves sessions already created as they are, and new ones start off.
  await t.setDefault(false)
  await t.seed("later")
  assert.equal(await t.own("later"), undefined)
  await t.set("before", true)
  assert.equal((await t.effective("before", true, T0)).on, true)
  assert.equal((await t.effective("child", false, T0)).on, false)
})

test("a session created under default-on is resumed without anyone touching its toggle", async () => {
  const e = await env({ a: bothFree })
  await e.toggles.setDefault(true)
  await e.toggles.seed("ses_1")
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.equal(e.prompts.length, 1)
})

test("turning the toggle off while waiting stops the resume", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  assert.equal(r.waiting().length, 1)
  await e.toggles.set("ses_1", false)
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.equal(e.prompts.length, 0)
  assert.equal(e.logs.some((l) => /ses_1: not resuming: session toggle off/.test(l)), true)
})

test("logs every failure, detected limit, schedule, wait and resume with reasons", async () => {
  const e = await env({ a: { five_hour: win(100, T0 + HOUR), seven_day: win(10, T0 + 99 * HOUR) } })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + HOUR), T0)
  e.usage.set("a", { five_hour: win(100, T0 + 2 * HOUR), seven_day: win(10, T0 + 99 * HOUR) })
  e.clock.t = T0 + HOUR + DEFAULTS.marginMs
  await r.tick()
  e.usage.set("a", bothFree)
  e.clock.t = T0 + 2 * HOUR + DEFAULTS.marginMs
  await r.tick()
  const log = e.logs.join("\n")
  assert.match(log, /run failed type=unknown status=- message="Claude Code subscription limit reached/)
  assert.match(log, /usage limit detected kind=five hour resetsAt=2026-10-31T13:00:00.000Z/)
  assert.match(log, /scheduled first check at 2026-10-31T13:01:00.000Z/)
  assert.match(log, /not yet available, next check at 2026-10-31T14:01:00.000Z/)
  assert.match(log, /ses_1: resumed \(usage verified\)/)
})

test("log lines redact tokens", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", { type: "x", message: "failed Bearer abcdefghijklmnop1234 access_token=sk-ant-oat01-TEST usage limit" }, T0)
  const joined = e.logs.join("\n")
  assert.equal(/abcdefghijklmnop1234|sk-ant-oat01-TEST/.test(joined), false)
  assert.match(joined, /\[redacted/)
})

test("the first real limit error is saved redacted and never overwritten", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  await r.onFailed("ses_1", { ...limitError(T0 + HOUR), response: { body: '{"authorization":"Bearer secrettokenvalue12345"}' } }, T0)
  const file = path.join(e.sampleDir, "limit-error.json")
  const first = await readFile(file, "utf8")
  assert.match(first, /subscription limit reached \(five hour\)/)
  assert.equal(/secrettokenvalue12345/.test(first), false)
  await r.onFailed("ses_1", limitError(T0 + 2 * HOUR, "seven day"), T0)
  assert.equal(await readFile(file, "utf8"), first)
})

test("an error that reads like a limit but is not detected is logged and sampled", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", { type: "unknown", message: "Your plan quota is exhausted for this period" }, T0)
  assert.equal(r.waiting().length, 0)
  assert.equal(e.logs.some((l) => /reads like a limit but is not one the detector knows/.test(l)), true)
  assert.match(await readFile(path.join(e.sampleDir, "unmatched-limit-like-error.json"), "utf8"), /quota is exhausted/)
})

// --- one plugin instance per project location ---

test("every location's instance hears the failure; only the one serving the session's location acts", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const owner = await e.make("/work")
  const other = await e.make("/elsewhere")
  await other.onFailed("ses_1", limitError(T0 + MIN), T0)
  await owner.onFailed("ses_1", limitError(T0 + MIN), T0)
  assert.equal(other.waiting().length, 0)
  assert.equal(owner.waiting().length, 1)
  e.clock.t = T0 + HOUR
  await other.tick()
  await owner.tick()
  assert.equal(e.prompts.length, 1)
  assert.equal(e.notices.length, 1)
  assert.equal(e.logs.filter((l) => l.includes("usage limit detected")).length, 1)
})

test("instances share one usage source: concurrent refreshes make one request per account", async () => {
  const e = await env({ a: bothFree })
  const deps = { now: () => e.clock.now(), random: () => 0, fetch: (async () => (e.fetches.push("a"), new Response(JSON.stringify(bothFree)))) as unknown as typeof fetch, authDir: e.authDir, snapshotPath: "" }
  const first = acquireUsage(e.host.storage, deps)
  const second = acquireUsage(e.host.storage, deps)
  assert.equal(await first.source, await second.source)
  await Promise.all([(await first.source).refresh(), (await second.source).refresh()])
  assert.equal(e.fetches.length, 1)
  first.release()
  second.release()
})

test("the log file gets every line with a timestamp", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "usage-resume-log-"))
  const log = createLog(dir, () => T0)
  log("hello world")
  await new Promise((resolve) => setTimeout(resolve, 150))
  assert.match(await readFile(path.join(dir, "usage-resume.log"), "utf8"), /^2026-10-31T12:00:00.000Z hello world\n$/)
})

test("createLog redacts every line, including ones that carry a raw error string", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "usage-resume-log-"))
  const log = createLog(dir, () => T0)
  const error = console.error
  console.error = () => {}
  try {
    log("event stream ended: Error: 401 Authorization: Bearer abcdefghijklmnop1234")
    await new Promise((resolve) => setTimeout(resolve, 100))
  } finally {
    console.error = error
  }
  const body = await readFile(path.join(dir, "usage-resume.log"), "utf8")
  assert.equal(body.includes("abcdefghijklmnop1234"), false)
  assert.match(body, /event stream ended/)
})

test("a limit on an opted-out session is recorded for the pill, then waits once the toggle is turned on", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  await r.onFailed("ses_1", { type: "x", message: `Claude Code subscription limit reached (five hour). Resets at ${new Date(T0 + 3_600_000).toISOString()}.` }, T0)
  assert.equal(r.waiting().length, 0)
  assert.ok(await r.limited("ses_1"))
  // Another location's instance answers from shared storage.
  assert.ok(e.storage.get("limited/ses_1"))
  e.storage.set("toggle/session/ses_1", { enabled: true })
  await r.reconcile()
  assert.equal(r.waiting().length, 1)
  assert.equal(typeof (await r.limited("ses_1"))?.resumesAt, "number")
  e.storage.set("toggle/session/ses_1", { enabled: false })
  await r.reconcile()
  assert.equal(r.waiting().length, 0)
  await r.onSettled("ses_1")
  assert.equal(await r.limited("ses_1"), undefined)
  assert.equal(e.storage.has("limited/ses_1"), false)
})

// No real usage limit can be triggered here: these drive the resumer with a simulated limit error (the shape read from the
// provider's source, see DESIGN.md), so they prove what is emitted, not that a live limit reaches it.
test("a limit on a session that resumes tells the user once as an error carrying the resume time; a moved time is info", async () => {
  const e = await env({ a: { five_hour: win(100, T0 + 3 * HOUR), seven_day: win(10, T0 + 100 * HOUR) } })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + HOUR), T0)
  assert.equal(e.told.length, 1)
  assert.equal(e.told[0]!.kind, "error")
  assert.match(e.told[0]!.title, /^Usage limit reached, resumes /)
  assert.equal(e.told[0]!.key, "usage-resume:limit:ses_1")
  assert.deepEqual(e.told[0]!.target, { session: "ses_1" })
  assert.equal("body" in e.told[0]!, false, "the RPC schema rejects an undefined string, so absent fields are absent")
  assert.equal(normalize(e.told[0], "usage-resume", 1, "sidecar")!.action?.type, "open-session")

  // The usage endpoint says the reset is later than the first estimate: the time moves, nothing new has failed.
  e.usage.set("a", { five_hour: win(100, T0 + 9 * HOUR), seven_day: win(10, T0 + 100 * HOUR) })
  e.clock.t = T0 + HOUR + 2 * MIN
  await r.tick()
  const moved = e.told.slice(1)
  assert.ok(moved.every((n) => n.kind === "info" && n.key === "usage-resume:resume:ses_1" && /^Resumes /.test(n.title)), JSON.stringify(moved))
})

test("a limit with auto-resume off is still an error, saying why nothing will resume", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0, {}, false)
  const r = await e.make()
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  assert.deepEqual(e.told.map((n) => [n.kind, n.title, n.body, n.key]), [["error", "Usage limit reached", "Auto-resume is off for this session.", "usage-resume:limit:ses_1"]])
})

test("giving up after the attempt cap is an error; a successful resume and a subagent say nothing", async () => {
  const e = await env({ a: bothFree }, { maxAttempts: 1 })
  const r = await e.make()
  stalled(e, "ses_1", T0)
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  e.clock.t = T0 + HOUR
  await r.tick()
  assert.equal(e.prompts.length, 1)
  assert.deepEqual(e.told.map((n) => n.key), ["usage-resume:limit:ses_1"], "the resume itself starts a turn: no notification")
  e.told.length = 0
  stalled(e, "ses_1", e.clock.t)
  await r.onFailed("ses_1", limitError(e.clock.t + MIN), e.clock.t)
  assert.deepEqual(e.told.map((n) => [n.kind, n.key]), [["error", "usage-resume:giveup:ses_1"]])
  e.told.length = 0
  stalled(e, "sub", e.clock.t, { parentID: "ses_1" })
  await r.onFailed("sub", limitError(e.clock.t + MIN), e.clock.t)
  assert.equal(e.told.length, 0)
})

test("a failing notify never breaks resuming", async () => {
  const e = await env({ a: bothFree })
  stalled(e, "ses_1", T0)
  const r = await e.make()
  r.notify = () => { throw new Error("boom") }
  await r.onFailed("ses_1", limitError(T0 + MIN), T0)
  assert.equal(r.waiting().length, 1)
  assert.ok(e.logs.some((l) => /could not notify/.test(l)))
})

// --- one process-wide registry across instances ---

test("two instances past the attempt cap send one give-up notice, and a replayed failure sends none", async () => {
  const e = await env({ a: bothFree })
  const key = stateKey("/work")
  e.storage.set(key, { ...emptyState(), attempts: { ses_1: { count: DEFAULTS.maxAttempts, lastAt: T0 - HOUR } } })
  stalled(e, "ses_1", T0, {}, false)
  const a = await e.make("/work")
  const b = await e.make("/work")
  await Promise.all([a.onFailed("ses_1", transient500, T0), b.onFailed("ses_1", transient500, T0)])
  assert.equal(e.notices.length, 1)
  assert.equal(e.told.filter((n) => n.key === "usage-resume:giveup:ses_1").length, 1)

  // The same failure event again, on every instance: the give-up notice was already sent.
  await Promise.all([a.onFailed("ses_1", transient500, T0), b.onFailed("ses_1", transient500, T0)])
  assert.equal(e.notices.length, 1)
  assert.equal(e.told.filter((n) => n.key === "usage-resume:giveup:ses_1").length, 1)
})

test("a replayed failure after a restart does not send a give-up notice already sent", async () => {
  const e = await env({ a: bothFree })
  const key = stateKey("/work")
  e.storage.set(key, { ...emptyState(), attempts: { ses_1: { count: DEFAULTS.maxAttempts, lastAt: T0 - HOUR } } })
  stalled(e, "ses_1", T0, {}, false)
  const before = await e.make("/work")
  await before.onFailed("ses_1", transient500, T0)
  assert.equal(e.notices.length, 1)

  // A new process: the singleton is gone and the state is seeded from shared storage again.
  resetShared()
  const after = await e.make("/work")
  const sibling = await e.make("/work")
  await Promise.all([after.onFailed("ses_1", transient500, T0), sibling.onFailed("ses_1", transient500, T0)])
  assert.equal(e.notices.length, 1)
  assert.equal(e.told.filter((n) => n.key === "usage-resume:giveup:ses_1").length, 1)
})

test("a success after the failure makes the pending give-up notice stale, so it is not sent", async () => {
  const e = await env({ a: bothFree })
  const key = stateKey("/work")
  e.storage.set(key, { ...emptyState(), attempts: { ses_1: { count: DEFAULTS.maxAttempts, lastAt: T0 - HOUR } } })
  stalled(e, "ses_1", T0, {}, false)
  const a = await e.make("/work")
  const b = await e.make("/work")

  // Hold the give-up claim's save so the success lands while the notice is still pending.
  const storage = e.host.storage as unknown as { set(key: string, value: unknown): Promise<void> }
  const originalSet = storage.set.bind(storage)
  let release!: () => void
  const gate = new Promise<void>((resolve) => (release = resolve))
  let entered!: () => void
  const reached = new Promise<void>((resolve) => (entered = resolve))
  let first = true
  storage.set = async (k: string, v: unknown) => {
    if (first) {
      first = false
      entered()
      await gate
    }
    await originalSet(k, v)
  }
  const failure = a.onFailed("ses_1", transient500, T0)
  await reached
  e.clock.t = T0 + MIN
  await b.onSettled("ses_1", true)
  release()
  await failure

  assert.equal(e.notices.length, 0)
  assert.equal(e.told.filter((n) => n.key === "usage-resume:giveup:ses_1").length, 0)
})
