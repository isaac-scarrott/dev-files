import type { State } from "./resume.js"

/** One session's last completed successful run, process-wide so an in-flight failure knows a success came after it. */
export interface Completion {
  /** Clock time the run completed, epoch ms. */
  readonly at: number
  /** Increases on every completion, even when two happen at the same clock value. */
  readonly seq: number
}

/**
 * The one session-state registry of this service process. The host loads one plugin instance per project location, and
 * every instance hears every failure event: a per-instance copy of the state lets each instance schedule, resume and
 * post the give-up notice on its own. So each location's state lives here, held on `globalThis`, and a failure event is
 * claimed in it before an instance acts.
 *
 * It holds no `ctx`: the instance that handles an event calls its own host, so a disposed instance never leaves the
 * registry pointing at a dead host.
 */
export interface Shared {
  /** One state object per storage key, shared by every instance serving that location. */
  readonly states: Map<string, State>
  /** The storage load happens once per key; every instance waits for the same one. */
  readonly seeding: Map<string, Promise<void>>
  /** Each session's last completed successful run, whichever location's instance saw it. */
  readonly completions: Map<string, Completion>
}

const SHARED_KEY = Symbol.for("opencode.usage-resume.state")

function shared(): Shared {
  const slot = globalThis as unknown as Record<symbol, Shared | undefined>
  let value = slot[SHARED_KEY]
  if (!value) {
    value = { states: new Map(), seeding: new Map(), completions: new Map() }
    slot[SHARED_KEY] = value
  }
  return value
}

/**
 * Join this process's registry, loading a location's state from storage on the first join. Instances that load after a
 * failure was stored keep the same object, so they do not each get their own copy of it.
 */
export async function acquire(
  key: string,
  empty: () => State,
  load: () => Promise<Partial<State> | undefined>,
): Promise<{ shared: Shared; state: State }> {
  const target = shared()
  let state = target.states.get(key)
  if (!state) {
    state = empty()
    target.states.set(key, state)
  }
  const initial = state
  let seeding = target.seeding.get(key)
  if (seeding === undefined) {
    seeding = (async () => {
      const stored = await load()
      if (!stored) return
      // Merge into the shared object so every already-joined instance sees the stored state too.
      initial.waiting = { ...initial.waiting, ...(stored.waiting ?? {}) }
      initial.attempts = { ...initial.attempts, ...(stored.attempts ?? {}) }
      initial.limited = { ...initial.limited, ...(stored.limited ?? {}) }
      initial.handled = { ...initial.handled, ...(stored.handled ?? {}) }
      initial.gaveUp = { ...initial.gaveUp, ...(stored.gaveUp ?? {}) }
      initial.succeeded = { ...initial.succeeded, ...(stored.succeeded ?? {}) }
    })()
    target.seeding.set(key, seeding)
    // A failed load should not leave every later instance awaiting the same rejection.
    seeding.catch(() => {
      if (target.seeding.get(key) === seeding) {
        target.seeding.delete(key)
        if (target.states.get(key) === initial) target.states.delete(key)
      }
    })
  }
  await seeding
  return { shared: target, state: initial }
}

/** Tests get a fresh process-like view: the singleton is removed. */
export function resetShared(): void {
  const slot = globalThis as unknown as Record<symbol, Shared | undefined>
  delete slot[SHARED_KEY]
}
