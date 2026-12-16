import { Plugin } from "@opencode/plugin"
import { publishActive } from "./active.js"
import { createLog } from "./diag.js"
import { createShellGuard } from "./foreground.js"
import { globalRegistry } from "./handoff.js"
import { Monitors, type Sessions, type Store } from "./manager.js"
import type { Notify } from "./notify.js"
import { parseOptions } from "./options.js"
import { spawnShell, systemClock } from "./process.js"
import { monitorControl } from "./control.js"
import { MonitorControl } from "./rpc.js"
import { registerTools } from "./tools.js"

const METADATA_KEY = "monitor"

export default Plugin.define({
  id: "monitor",
  async setup(ctx) {
    if (process.env.T3CODE_CLI_PATH || process.env.T3CODE_DESKTOP_HOST_SCOPE || process.env.T3CODE_THREAD_ID) return
    const options = parseOptions(ctx.options)
    const log = createLog(options.logDir, () => Date.now())
    const store: Store = {
      get: (key) => ctx.storage.get(key),
      set: (key, value) => ctx.storage.set(key, value as never),
      remove: (key) => ctx.storage.remove(key),
      scan: async (prefix) => {
        const found: { key: string; value: unknown }[] = []
        let after: string | undefined
        do {
          const page = await ctx.storage.scan({ prefix, after, limit: 100 })
          found.push(...page.entries.map((entry) => ({ key: entry.key, value: entry.value })))
          after = page.next
        } while (after)
        return found
      },
    }
    const sessions: Sessions = {
      state: async (sessionID) => {
        const info = await ctx.session.get({ sessionID: sessionID as never }).catch(() => undefined)
        return info ? (info.time.archived ? "archived" : "active") : undefined
      },
      // Always straight into the session, idle or busy; the caller never chooses.
      prompt: async (sessionID, text, meta) => {
        await ctx.session.prompt({ sessionID: sessionID as never, text, delivery: "steer", metadata: { [METADATA_KEY]: meta } })
      },
    }
    // Registered below; until then (and after the cleanup starts) there is nowhere to send.
    let control: Awaited<ReturnType<typeof ctx.rpc.register<typeof MonitorControl>>> | undefined
    const notify: Notify = (notification) => void control?.events.emit("notify", { ...notification }).catch((error) => log(`could not send a notification: ${String(error)}`))
    const monitors = new Monitors({ options, clock: systemClock, spawn: spawnShell, store, sessions, log, origin: ctx.location.directory, registry: globalRegistry(options.killGraceSeconds * 1000), notify })
    // Other plugins (session-procs) must leave these process groups alone; the answer is process-wide and live.
    const unpublish = publishActive(() => monitors.active())
    const tools = await ctx.tool.transform((editor) => registerTools(editor, monitors, ctx, options))

    // A foreground wait holds the turn open until it ends, and dies with a service restart. Refuse it and say what to do
    // instead: the same command under monitor.start wakes the session, even after a restart.
    await ctx.tool.hook("execute.before", createShellGuard(options.blockForegroundSleepSeconds))

    // The desktop row's Stop button. A monitor belongs to one session, and only that session's row may stop it.
    const handlers = monitorControl(monitors)
    control = await ctx.rpc.register(MonitorControl, {
      running: (input) => handlers.running(input as Parameters<typeof handlers.running>[0]),
      list: (input) => handlers.list(input as Parameters<typeof handlers.list>[0]),
      stop: (input) => handlers.stop(input as Parameters<typeof handlers.stop>[0]),
    })

    // After the control is registered, so what restore announces (restarted, lost) can be sent, and after this setup
    // returns: a lost-monitor notice steers a session, and a session in a project whose own plugin setup has not
    // returned cannot take it (a circular wait that left eight sessions busy on 2026-11-15 21:44).
    monitors.restoreAfterSetup()

    const abort = new AbortController()
    const listen = async () => {
      while (!abort.signal.aborted) {
        try {
          for await (const event of ctx.event.subscribe({ types: ["session.deleted", "session.archived"], signal: abort.signal })) {
            await monitors.removeSession(event.data.sessionID)
          }
        } catch (error) {
          if (abort.signal.aborted) return
          log(`event stream ended: ${String(error)}`)
        }
        await new Promise((resolve) => setTimeout(resolve, 5000))
      }
    }
    void listen()
    log(`loaded for ${ctx.location.directory}; logs in ${options.logDir}`)

    return async () => {
      abort.abort()
      unpublish()
      const registered = control
      control = undefined
      await registered?.dispose()
      await tools.dispose()
      await monitors.dispose()
    }
  },
})
