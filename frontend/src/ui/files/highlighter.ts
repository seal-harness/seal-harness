import type { Language } from '../../core/files/language'

/** Longest a file may take to colour before the worker is stopped and the text stays plain. */
const TIME_LIMIT = 10_000

type Waiting = (lines: unknown) => void

let worker: Worker | null = null
let nextId = 0
const waiting = new Map<number, Waiting>()

/** Stop the worker (a hung grammar can't be interrupted otherwise); everything waiting stays plain. */
function stop() {
  worker?.terminate()
  worker = null
  for (const done of waiting.values()) done(null)
  waiting.clear()
}

function start(): Worker | null {
  if (worker) return worker
  if (typeof Worker === 'undefined') return null
  try {
    worker = new Worker(new URL('./highlight.worker.ts', import.meta.url), { type: 'module' })
  } catch {
    return null
  }
  worker.onmessage = (e: MessageEvent<{ id: number; lines: unknown }>) => {
    const done = waiting.get(e.data.id)
    waiting.delete(e.data.id)
    done?.(e.data.lines)
  }
  worker.onerror = stop
  return worker
}

/**
 * Asks the worker for a text's tokens. The answer is unchecked (see
 * readTokens) and is null when colouring failed, took too long or was
 * cancelled; `cancel` drops the request.
 */
export function highlight(lang: Language, text: string, done: (lines: unknown) => void): () => void {
  const w = start()
  if (!w) {
    done(null)
    return () => undefined
  }
  const id = nextId++
  const timer = setTimeout(stop, TIME_LIMIT)
  waiting.set(id, (lines) => { clearTimeout(timer); done(lines) })
  w.postMessage({ id, lang, text })
  return () => {
    clearTimeout(timer)
    waiting.delete(id)
  }
}
