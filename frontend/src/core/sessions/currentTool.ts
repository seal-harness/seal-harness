import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import { HIDDEN } from '../transcript/tools'

/** The input fields that say what a running tool does, most telling first. */
const TELLING = ['command', 'cmd', 'shell_command', 'script', 'code', 'file_path', 'path', 'pattern', 'query', 'url']
const LONGEST = 100

/** "SHELL_EXEC: make lint": the tool and its most telling input, or the raw input when it isn't JSON. */
export function toolLabel(tool: string, input: string): string {
  if (HIDDEN.has(tool)) return tool
  let detail = input
  try {
    const parsed: unknown = JSON.parse(input)
    detail = ''
    if (typeof parsed === 'object' && parsed !== null) {
      const o = parsed as Record<string, unknown>
      const hit = TELLING.map((k) => o[k]).find((v): v is string => typeof v === 'string' && v.length > 0)
      if (hit !== undefined) detail = hit
    }
  } catch {
    // Not JSON: the input as sent.
  }
  detail = detail.replace(/\s+/g, ' ').trim()
  if (!detail) return tool
  return `${tool}: ${detail.length > LONGEST ? `${detail.slice(0, LONGEST)}…` : detail}`
}

/**
 * The tool the session runs now, as the gateway announces each one before it
 * runs; null when none was announced in the current turn.
 */
export function followCurrentTool(live: LiveConnection, sessionId: string): Store<string | null> & { follow(): () => void } {
  const store = createStore<string | null>(null)
  return {
    get: store.get,
    subscribe: store.subscribe,
    follow: () => live.onFrame((f) => {
      if (f.type !== 'activity' || f.sessionId !== sessionId) return
      const a = f.activity
      if (a.kind === 'tool-call') store.set(toolLabel(a.tool, a.input))
      else if (a.kind === 'turn-error' || (a.kind === 'turn' && a.state !== 'running' && a.state !== 'stopping')) store.set(null)
    }),
  }
}
