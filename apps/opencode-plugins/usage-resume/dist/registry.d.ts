import type { State } from "./resume.js";
/** One session's last completed successful run, process-wide so an in-flight failure knows a success came after it. */
export interface Completion {
    /** Clock time the run completed, epoch ms. */
    readonly at: number;
    /** Increases on every completion, even when two happen at the same clock value. */
    readonly seq: number;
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
    readonly states: Map<string, State>;
    /** The storage load happens once per key; every instance waits for the same one. */
    readonly seeding: Map<string, Promise<void>>;
    /** Each session's last completed successful run, whichever location's instance saw it. */
    readonly completions: Map<string, Completion>;
}
/**
 * Join this process's registry, loading a location's state from storage on the first join. Instances that load after a
 * failure was stored keep the same object, so they do not each get their own copy of it.
 */
export declare function acquire(key: string, empty: () => State, load: () => Promise<Partial<State> | undefined>): Promise<{
    shared: Shared;
    state: State;
}>;
/** Tests get a fresh process-like view: the singleton is removed. */
export declare function resetShared(): void;
