/**
 * One session's open questions, as its page shows them.
 *
 *   const asks = openAsks(ports, sessionId, live)
 *   asks.get()        the open questions, oldest first
 *   asks.subscribe(fn)
 *
 * The list is loaded once, when the first subscriber arrives, and then
 * kept up to date from the live stream's `ask` and `ask_resolved` frames
 * for this session. Frames are followed only while something subscribes.
 *
 * Only ordinary questions are answerable here. An approval (`gate`) is
 * listed, so the page can say one is waiting, but nothing in this module
 * can decide it.
 */

import { getQuestions } from '../api/questions'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { Ask, AskOption } from '../wire/stream'

export type AnswerState = { phase: 'idle' }

export type OpenAsk = {
  id: string
  question: string
  options: readonly AskOption[]
  /** False for an approval: this page shows it but can't decide it. */
  answerable: boolean
  state: AnswerState
}

const IDLE: AnswerState = { phase: 'idle' }

function toOpen(a: Ask): OpenAsk {
  const answerable = a.kind === 'ask_human'
  return { id: a.id, question: a.question, options: answerable ? a.options : [], answerable, state: IDLE }
}

export function openAsks(ports: Ports, sessionId: string, live: LiveConnection): Store<readonly OpenAsk[]> {
  const store = createStore<readonly OpenAsk[]>([])
  // Questions resolved while this page was open; a late list never brings them back.
  const gone = new Set<string>()
  let loading = false
  let listeners = 0
  let offFrames: (() => void) | null = null

  const add = (asks: readonly Ask[]) => {
    const known = new Set(store.get().map((a) => a.id))
    const fresh = asks.filter((a) => !gone.has(a.id) && !known.has(a.id)).map(toOpen)
    if (fresh.length > 0) store.set([...store.get(), ...fresh])
  }
  const remove = (id: string) => {
    gone.add(id)
    if (store.get().some((a) => a.id === id)) store.set(store.get().filter((a) => a.id !== id))
  }

  const start = () => {
    offFrames = live.onFrame((f) => {
      if (!('sessionId' in f) || f.sessionId !== sessionId) return
      if (f.type === 'ask') add([f.ask])
      else if (f.type === 'ask_resolved') remove(f.askId)
    })
    if (loading) return
    loading = true
    void getQuestions(ports, sessionId).then((r) => { if (r.ok) add(r.value) })
  }

  return {
    get: store.get,
    subscribe(fn) {
      if (listeners++ === 0) start()
      const off = store.subscribe(fn)
      return () => {
        off()
        if (--listeners === 0) {
          offFrames?.()
          offFrames = null
        }
      }
    },
  }
}
