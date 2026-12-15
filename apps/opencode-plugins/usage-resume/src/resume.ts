import type { Plugin } from "@opencode/plugin"
import { detectProviderCooldown, detectTransientFailure, detectUsageLimit, type ErrorLike, type TransientFailure, type UsageLimit } from "./detect.js"
import type { Options } from "./options.js"
import { decide, decideTransient, type Waiting } from "./plan.js"
import { LIMIT_LIKE, oneLine, type Samples } from "./diag.js"
import type { Outgoing } from "./notify.js"
import { acquire, type Shared } from "./registry.js"
import type { Toggles } from "./toggles.js"
import { availability, type UsageSource } from "./usage.js"

/** The slice of the plugin context the resumer uses; tests supply a fake. */
export type Host = Pick<Plugin.Context, "session" | "storage">

type Session = Awaited<ReturnType<Host["session"]["get"]>>

export interface Attempts {
  count: number
  lastAt: number
}

/** A session whose last run hit a usage limit, whether or not it opted in to resuming. */
export interface Limited {
  at: number
  kind?: string
  resetsAt?: number
  /** When the next check for it is due, while it waits to resume. Only in the shared copy. */
  dueAt?: number
}

const limitedKey = (sessionID: string) => `limited/${sessionID}`

export interface State {
  waiting: Record<string, Waiting>
  attempts: Record<string, Attempts>
  limited: Record<string, Limited>
  /** Newest failure event (its created time) already claimed per session; replays and sibling instances lose the claim. */
  handled: Record<string, number>
  /** Failure event time a give-up notice was claimed for per session; at most one notice per give-up. */
  gaveUp: Record<string, number>
  /** When a session last completed a run successfully, epoch ms; a failure older than this is stale. */
  succeeded: Record<string, number>
}

export interface Clock {
  now(): number
  sleep(ms: number): Promise<void>
}

const MAX_ANNOUNCEMENTS = 3
const REANNOUNCE_MS = 5 * 60_000
// A run that started this long after the failure was recorded was started by someone else.
const TOUCH_SLACK_MS = 2_000

export function emptyState(): State {
  return { waiting: {}, attempts: {}, limited: {}, handled: {}, gaveUp: {}, succeeded: {} }
}

/** One state key per project location: the server runs one plugin instance per location over one shared storage. */
export function stateKey(directory: string): string {
  let hash = 2166136261
  for (const char of directory) hash = Math.imul(hash ^ char.charCodeAt(0), 16777619) >>> 0
  return `state/v2/${hash.toString(16)}`
}

export function formatTime(at: number, now: number): string {
  const date = new Date(at)
  const sameDay = date.toDateString() === new Date(now).toDateString()
  return sameDay
    ? date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
    : date.toLocaleString([], { weekday: "short", hour: "2-digit", minute: "2-digit" })
}

export class Resumer {
  private busy = false

  /** Called with a session id when what the GUI shows for it may have changed. */
  changed: (sessionID: string) => void = () => {}

  /**
   * Called with what the user should hear. A wake that starts a turn says nothing (the run's own outcome does), so this is
   * the limit itself, a resume that moved, and giving up. The timeline notices stay the record in the session.
   */
  notify: (notification: Outgoing) => void = () => {}

  private constructor(
    private readonly host: Host,
    private readonly options: Options,
    private readonly clock: Clock,
    private readonly usage: UsageSource,
    private readonly state: State,
    private readonly shared: Shared,
    private readonly toggles: Toggles,
    private readonly samples: Samples,
    private readonly directory: string,
    private readonly key: string,
    private readonly log: (message: string) => void,
  ) {}

  static async create(
    host: Host,
    options: Options,
    clock: Clock,
    usage: UsageSource,
    toggles: Toggles,
    samples: Samples,
    /** The project location this instance serves; it acts only on sessions that live there. */
    directory: string,
    log: (message: string) => void = () => {},
  ): Promise<Resumer> {
    const key = stateKey(directory)
    const { shared, state } = await acquire(
      key,
      emptyState,
      async () => (await host.storage.get(key).catch(() => undefined)) as Partial<State> | undefined,
    )
    return new Resumer(host, options, clock, usage, state, shared, toggles, samples, directory, key, log)
  }

  /** Session IDs currently waiting, for tests and diagnostics. */
  waiting(): readonly Waiting[] {
    return Object.values(this.state.waiting)
  }

  /**
   * The usage limit the session is stopped at, while it is stopped: set when a run fails on it, cleared when the session
   * moves on, and ignored once a stated reset time has passed (nothing would clear it for an opted-out session).
   * Read from shared storage, not this instance's state: the GUI asks whichever location's instance answers its call, and
   * only the instance that serves the session's location saw the failure.
   */
  async limited(sessionID: string): Promise<{ resumesAt?: number } | undefined> {
    const entry = (await this.host.storage.get(limitedKey(sessionID)).catch(() => undefined)) as Limited | undefined
    if (!entry) return undefined
    if (entry.resetsAt !== undefined && entry.resetsAt <= this.clock.now()) return undefined
    return { resumesAt: entry.dueAt }
  }

  /**
   * The session is stopped at a usage limit. Called when a run fails on it, and from the retry hook, which sees the limit
   * long before OpenCode gives up retrying an opted-out session.
   */
  async markLimited(sessionID: string, limit: UsageLimit, at: number): Promise<void> {
    const known = this.state.limited[sessionID]
    if (known && known.resetsAt === limit.resetsAt) return
    this.state.limited[sessionID] = { at: known?.at ?? at, kind: limit.kind, resetsAt: limit.resetsAt }
    await this.save()
    this.changed(sessionID)
  }

  /**
   * Brings waiting in line with the toggles of the sessions this instance saw stop at a limit: turned on while stopped,
   * start waiting; turned off, stop. The toggle is set through whichever instance answers the GUI, so the owner catches up
   * here (and on `tick`) instead of being told.
   */
  async reconcile(sessionID?: string): Promise<void> {
    for (const id of sessionID ? [sessionID] : Object.keys(this.state.limited)) {
      const entry = this.state.limited[id]
      if (!entry) continue
      if (entry.resetsAt !== undefined && entry.resetsAt <= this.clock.now()) continue
      const info = await this.host.session.get({ sessionID: id }).catch(() => undefined)
      if (!info || info.parentID !== undefined || info.time.archived !== undefined) continue
      const on = (await this.toggles.effective(id, true, info.time.created)).on
      if (on && !this.state.waiting[id]) await this.register(id, entry, entry.at)
      else if (!on && this.state.waiting[id]) await this.drop(id, "toggled off")
    }
  }

  attempts(sessionID: string): Attempts | undefined {
    return this.state.attempts[sessionID]
  }

  /**
   * A run failed. A usage limit starts waiting when the session opted in; a transient provider error starts waiting
   * without asking, since it is neither a usage wall nor a choice the user makes.
   */
  async onFailed(sessionID: string, error: ErrorLike | undefined, at: number): Promise<void> {
    if (!error) return
    const seq = this.completionSeq(sessionID)
    const info = await this.host.session.get({ sessionID }).catch(() => undefined)
    // Every location's instance hears every session's events; only the one serving the session's location acts.
    if (info && info.location.directory !== this.directory) return
    // Claim the event before acting: a sibling instance or a replay of the same failure must leave it to one handler.
    if (!this.claimFailure(sessionID, at)) {
      this.log(`${sessionID}: skip: failure event at ${new Date(at).toISOString()} already handled`)
      return
    }
    this.log(`${sessionID}: run failed type=${error.type ?? "?"} status=${error.status ?? "-"} message="${oneLine(error.message)}"`)
    // A usage wall first: a 429 that carries a limit is not transient, and neither is a cooldown.
    const limit = detectUsageLimit(error, at) ?? detectProviderCooldown(error)
    const transient = limit || !this.options.transientRetry ? undefined : detectTransientFailure(error)
    if (!limit && !transient) {
      if (LIMIT_LIKE.test(`${error.message ?? ""} ${error.response?.body ?? ""}`)) {
        this.log(`${sessionID}: error reads like a limit but is not one the detector knows; not resuming`)
        await this.samples.saveFirst("unmatched-limit-like-error", error)
      }
      return
    }

    if (!info) return this.skip(sessionID, "session not found")
    if (info.time.archived !== undefined) return this.skip(sessionID, "archived")
    if (info.parentID !== undefined) return this.skip(sessionID, "subagent")
    if (this.stale(sessionID, at, seq)) {
      this.log(`${sessionID}: not resuming: session completed after the failure`)
      await this.save()
      return
    }
    if (limit) return this.onLimit(sessionID, info, error, limit, at, seq)
    if (transient) return this.onTransient(sessionID, transient, at, seq)
  }

  /** A usage limit: record it for the pill, then wait only if this session opted in. */
  private async onLimit(sessionID: string, info: Session, error: ErrorLike, limit: UsageLimit, at: number, seq: number): Promise<void> {
    this.log(`${sessionID}: usage limit detected kind=${limit.kind ?? "unknown"} resetsAt=${limit.resetsAt ? new Date(limit.resetsAt).toISOString() : "not stated"}`)
    await this.samples.saveFirst("limit-error", error)
    await this.markLimited(sessionID, limit, at)
    const toggle = await this.toggles.effective(sessionID, true, info.time.created)
    if (!toggle.on) {
      this.tell(sessionID, "error", "Usage limit reached", "limit", "Auto-resume is off for this session.")
      return this.skip(sessionID, toggle.why)
    }
    if (await this.capped(sessionID, "Usage limit reached again", at, seq)) return
    if (this.stale(sessionID, at, seq)) return this.skip(sessionID, "session completed after the failure")
    await this.register(sessionID, limit, at)
  }

  /** A provider error that is expected to clear: retry it on its own schedule, no opt-in and no usage reading. */
  private async onTransient(sessionID: string, transient: TransientFailure, at: number, seq: number): Promise<void> {
    this.log(`${sessionID}: transient provider error (${transient.reason}); retrying automatically`)
    if (await this.capped(sessionID, "Provider error again", at, seq)) return
    if (this.stale(sessionID, at, seq)) return this.skip(sessionID, "session completed after the failure")
    await this.registerTransient(sessionID, at, this.state.attempts[sessionID]?.count ?? 0)
  }

  /** Claims a failure event synchronously, so sibling instances and replays leave it to one handler. */
  private claimFailure(sessionID: string, at: number): boolean {
    const seen = this.state.handled[sessionID]
    if (seen !== undefined && at <= seen) return false
    this.state.handled[sessionID] = at
    return true
  }

  private completionSeq(sessionID: string): number {
    return this.shared.completions.get(sessionID)?.seq ?? 0
  }

  private succeededAt(sessionID: string): number | undefined {
    const completed = this.shared.completions.get(sessionID)
    const stored = this.state.succeeded[sessionID]
    if (completed === undefined) return stored
    if (stored === undefined) return completed.at
    return Math.max(completed.at, stored)
  }

  /** A success after this failure started makes the failure stale: do not act on it or post a late notice. */
  private stale(sessionID: string, at: number, seq: number): boolean {
    if (this.completionSeq(sessionID) !== seq) return true
    const done = this.succeededAt(sessionID)
    return done !== undefined && at < done
  }

  /** The attempt cap: tells the user and stops, returning true when it applied. */
  private async capped(sessionID: string, again: string, at: number, seq: number): Promise<boolean> {
    const attempts = this.state.attempts[sessionID]
    if (!attempts || attempts.count < this.options.maxAttempts) return false
    this.log(`${sessionID}: skip: attempt cap reached (${attempts.count}/${this.options.maxAttempts} resumes)`)
    delete this.state.waiting[sessionID]
    const prior = this.state.gaveUp[sessionID]
    if (prior !== undefined && at <= prior) {
      this.log(`${sessionID}: give-up notice already sent for this failure`)
      await this.save()
      return true
    }
    if (this.noticeStale(sessionID, at, seq)) {
      this.log(`${sessionID}: not sending give-up notice: session completed after the failure`)
      await this.save()
      return true
    }
    // Claim the notice before sending, and persist the claim: a sibling instance, a replay or a restart cannot send it again.
    this.state.gaveUp[sessionID] = at
    await this.save()
    if (this.noticeStale(sessionID, at, seq)) {
      this.log(`${sessionID}: not sending give-up notice: session completed after the failure`)
      return true
    }
    this.tell(sessionID, "error", `${again}, not resuming`, "giveup", `Stopped after ${attempts.count} automatic resumes.`)
    await this.notice(sessionID, `${again} after ${attempts.count} automatic resumes. Not resuming automatically.`)
    return true
  }

  private noticeStale(sessionID: string, at: number, seq: number): boolean {
    if (this.stale(sessionID, at, seq)) return true
    const done = this.succeededAt(sessionID)
    return done !== undefined && at <= done
  }

  private skip(sessionID: string, reason: string): void {
    this.log(`${sessionID}: not resuming: ${reason}`)
  }

  /** The session moved on without us (a user prompt, a run, deletion, completion): stop waiting for it. */
  async onSettled(sessionID: string, completed = false): Promise<void> {
    const now = this.clock.now()
    const known = completed && (
      this.state.waiting[sessionID] !== undefined ||
      this.state.limited[sessionID] !== undefined ||
      this.state.attempts[sessionID] !== undefined ||
      this.state.handled[sessionID] !== undefined ||
      this.state.gaveUp[sessionID] !== undefined ||
      this.state.succeeded[sessionID] !== undefined
    )
    if (completed) {
      // Bump the sequence even for sessions this state has not seen yet: a failure already being handled must go stale.
      const prior = this.shared.completions.get(sessionID)
      this.shared.completions.set(sessionID, { at: now, seq: (prior?.seq ?? 0) + 1 })
    }
    let changed = false
    if (this.state.waiting[sessionID]) {
      delete this.state.waiting[sessionID]
      changed = true
    }
    if (this.state.limited[sessionID]) {
      delete this.state.limited[sessionID]
      await this.host.storage.remove(limitedKey(sessionID)).catch(() => {})
      changed = true
    }
    if (completed && this.state.attempts[sessionID]) {
      delete this.state.attempts[sessionID]
      changed = true
    }
    if (known && this.state.succeeded[sessionID] !== now) {
      this.state.succeeded[sessionID] = now
      changed = true
    }
    if (changed) {
      await this.save()
      this.changed(sessionID)
    }
  }

  /** Look at every waiting session that is due. Call on an interval; after sleep the first call catches up. */
  async tick(): Promise<void> {
    if (this.busy) return
    this.busy = true
    try {
      await this.reconcile().catch((error) => this.log(`reconcile: ${String(error)}`))
      const now = this.clock.now()
      const due = Object.values(this.state.waiting)
        .filter((w) => w.dueAt <= now)
        .sort((a, b) => a.dueAt - b.dueAt)
      let first = true
      for (const waiting of due) {
        if (!first && this.options.staggerMs > 0) await this.clock.sleep(this.options.staggerMs)
        first = false
        await this.process(waiting.sessionID).catch((error) => this.log(`${waiting.sessionID}: ${String(error)}`))
      }
    } finally {
      this.busy = false
    }
  }

  private async register(sessionID: string, limit: UsageLimit, stalledAt: number): Promise<void> {
    const prior = this.state.attempts[sessionID]?.count ?? 0
    const backoff = prior > 0 ? this.options.retryBackoffMs * 2 ** (prior - 1) : 0
    const notBefore = stalledAt + this.options.marginMs + backoff
    const waiting: Waiting = {
      sessionID,
      stalledAt,
      notBefore,
      dueAt: notBefore,
      kind: limit.kind,
      resetsAt: limit.resetsAt,
      unverified: 0,
      announcements: 0,
    }
    const decision = await this.evaluate(waiting)
    waiting.dueAt = decision.action === "wait" ? decision.at : waiting.notBefore
    this.state.waiting[sessionID] = waiting
    this.log(`${sessionID}: scheduled first check at ${new Date(waiting.dueAt).toISOString()} (not before ${new Date(notBefore).toISOString()}, attempt ${prior + 1}/${this.options.maxAttempts})`)
    await this.announce(waiting)
    await this.save()
    this.changed(sessionID)
  }

  /**
   * A transient failure has its own delay and asks nothing of the usage endpoint. Announcing it would only repeat the
   * failed run's own error; a retry that works starts a turn that reports for itself.
   */
  private async registerTransient(sessionID: string, stalledAt: number, prior: number): Promise<void> {
    const delays = this.options.transientBackoffMs
    const delay = delays[Math.min(prior, delays.length - 1)]!
    const notBefore = stalledAt + delay
    this.state.waiting[sessionID] = {
      sessionID,
      stalledAt,
      notBefore,
      dueAt: notBefore,
      mode: "transient",
      unverified: 0,
      announcements: 0,
    }
    this.log(`${sessionID}: scheduled first check at ${new Date(notBefore).toISOString()} (transient provider error, retry ${prior + 1}/${this.options.maxAttempts} in ${Math.round(delay / 1000)}s)`)
    await this.save()
    this.changed(sessionID)
  }

  private async evaluate(waiting: Waiting) {
    const now = this.clock.now()
    if (waiting.mode === "transient") return decideTransient(waiting, now)
    const readings = await this.usage.refresh().catch(() => [])
    const a = availability(readings, now, waiting.stalledAt)
    const nextPoll = this.usage.nextPollAt(readings.map((r) => r.id))
    return decide(waiting, a, now, this.options.marginMs, nextPoll)
  }

  private async process(sessionID: string): Promise<void> {
    const waiting = this.state.waiting[sessionID]
    if (!waiting) return
    if (this.clock.now() - waiting.stalledAt > this.options.maxWaitMs) return this.drop(sessionID, "waited too long")

    const info = await this.host.session.get({ sessionID }).catch(() => undefined)
    if (!info) return this.drop(sessionID, "deleted")
    if (info.time.archived !== undefined) return this.drop(sessionID, "archived")
    if (info.time.busy !== undefined && (info.time.idle === undefined || info.time.busy > info.time.idle)) return this.drop(sessionID, "running again")
    if (info.time.busy !== undefined && info.time.busy > waiting.stalledAt + TOUCH_SLACK_MS) return this.drop(sessionID, "touched since the stall")
    if (info.outcome !== undefined && info.outcome !== "failed") return this.drop(sessionID, `finished ${info.outcome}`)
    // A transient retry does not depend on the usage-limit opt-in. For a limit, the toggle can be turned off while
    // waiting; it is read again at the moment of resuming.
    if (waiting.mode !== "transient") {
      const toggle = await this.toggles.effective(sessionID, info.parentID === undefined, info.time.created)
      if (!toggle.on) return this.drop(sessionID, toggle.why)
    }

    const decision = await this.evaluate(waiting)
    if (decision.action === "wait") {
      waiting.dueAt = decision.at
      this.log(`${sessionID}: not yet available, next check at ${new Date(decision.at).toISOString()}${decision.unverified ? " (reset passed, usage not confirmed)" : ""}`)
      if (decision.unverified) waiting.unverified += 1
      await this.announce(waiting)
      await this.save()
      return
    }

    // Forget the stall before sending: the prompt's own events must not look like the user touching the session.
    delete this.state.waiting[sessionID]
    const attempts = this.state.attempts[sessionID] ?? { count: 0, lastAt: 0 }
    this.state.attempts[sessionID] = { count: attempts.count + 1, lastAt: this.clock.now() }
    await this.save()
    try {
      await this.host.session.prompt({ sessionID, text: this.options.prompt, delivery: "queue" })
      const how = waiting.mode === "transient" ? "after a transient provider error" : decision.verified ? "usage verified" : "reset time only"
      this.log(`${sessionID}: resumed (${how})`)
    } catch (error) {
      this.log(`${sessionID}: resume failed: ${String(error)}`)
      this.state.waiting[sessionID] = { ...waiting, dueAt: this.clock.now() + this.options.retryBackoffMs }
      await this.save()
    }
  }

  private async drop(sessionID: string, reason: string): Promise<void> {
    this.log(`${sessionID}: not resuming: ${reason}`)
    delete this.state.waiting[sessionID]
    await this.save()
    this.changed(sessionID)
  }

  private async announce(waiting: Waiting): Promise<void> {
    if (waiting.announcements >= MAX_ANNOUNCEMENTS) return
    if (waiting.announcedAt !== undefined && Math.abs(waiting.dueAt - waiting.announcedAt) < REANNOUNCE_MS) return
    waiting.announcedAt = waiting.dueAt
    waiting.announcements += 1
    const at = formatTime(waiting.dueAt, this.clock.now())
    // The first announcement is the limit being hit; later ones are the resume time moving, which starts no turn.
    if (waiting.announcements === 1) this.tell(waiting.sessionID, "error", `Usage limit reached, resumes ${at}`, "limit")
    else this.tell(waiting.sessionID, "info", `Resumes ${at}`, "resume")
    await this.notice(waiting.sessionID, `Claude usage limit reached. Resumes automatically at ${at}.`)
  }

  private tell(sessionID: string, kind: Outgoing["kind"], title: string, key: "limit" | "resume" | "giveup", body?: string): void {
    try {
      // No `body: undefined`: the RPC event's schema rejects an undefined string.
      this.notify({ kind, title, ...(body === undefined ? {} : { body }), key: `usage-resume:${key}:${sessionID}`, target: { session: sessionID }, at: this.clock.now() })
    } catch (error) {
      this.log(`${sessionID}: could not notify: ${String(error)}`)
    }
  }

  /** A timeline notice that does not wake the session. */
  private async notice(sessionID: string, text: string): Promise<void> {
    if (!this.options.notices) return
    await this.host.session
      .synthetic({ sessionID, text, description: text, delivery: "queue", resume: false })
      .catch((error) => this.log(`${sessionID}: notice failed: ${String(error)}`))
  }

  private async save(): Promise<void> {
    await this.host.storage.set(this.key, this.state as never)
    for (const [id, entry] of Object.entries(this.state.limited)) {
      await this.host.storage.set(limitedKey(id), { ...entry, dueAt: this.state.waiting[id]?.dueAt } as never)
    }
  }
}
