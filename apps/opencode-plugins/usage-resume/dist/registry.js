const SHARED_KEY = Symbol.for("opencode.usage-resume.state");
function shared() {
    const slot = globalThis;
    let value = slot[SHARED_KEY];
    if (!value) {
        value = { states: new Map(), seeding: new Map(), completions: new Map() };
        slot[SHARED_KEY] = value;
    }
    return value;
}
/**
 * Join this process's registry, loading a location's state from storage on the first join. Instances that load after a
 * failure was stored keep the same object, so they do not each get their own copy of it.
 */
export async function acquire(key, empty, load) {
    const target = shared();
    let state = target.states.get(key);
    if (!state) {
        state = empty();
        target.states.set(key, state);
    }
    const initial = state;
    let seeding = target.seeding.get(key);
    if (seeding === undefined) {
        seeding = (async () => {
            const stored = await load();
            if (!stored)
                return;
            // Merge into the shared object so every already-joined instance sees the stored state too.
            initial.waiting = { ...initial.waiting, ...(stored.waiting ?? {}) };
            initial.attempts = { ...initial.attempts, ...(stored.attempts ?? {}) };
            initial.limited = { ...initial.limited, ...(stored.limited ?? {}) };
            initial.handled = { ...initial.handled, ...(stored.handled ?? {}) };
            initial.gaveUp = { ...initial.gaveUp, ...(stored.gaveUp ?? {}) };
            initial.succeeded = { ...initial.succeeded, ...(stored.succeeded ?? {}) };
        })();
        target.seeding.set(key, seeding);
        // A failed load should not leave every later instance awaiting the same rejection.
        seeding.catch(() => {
            if (target.seeding.get(key) === seeding) {
                target.seeding.delete(key);
                if (target.states.get(key) === initial)
                    target.states.delete(key);
            }
        });
    }
    await seeding;
    return { shared: target, state: initial };
}
/** Tests get a fresh process-like view: the singleton is removed. */
export function resetShared() {
    const slot = globalThis;
    delete slot[SHARED_KEY];
}
//# sourceMappingURL=registry.js.map