/**
 * One session's open questions, as its page shows them.
 *
 *   const asks = openAsks(ports, sessionId, live)
 *   asks.get()        the open questions, oldest first
 *   asks.subscribe(fn)
 *   asks.answer(id, text)   answers an open question; its `state` shows how it went
 *
 * The list is loaded once, when the first subscriber arrives, and then
 * kept up to date from the live stream's `ask` and `ask_resolved` frames
 * for this session. Frames are followed only while something subscribes.
 *
 * Only ordinary questions are answerable here. An approval (`gate`) is
 * listed, so the page can say one is waiting, but nothing in this module
 * can decide it.
 */

import { answerQuestion, getQuestions } from '../api/questions'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { Ask, AskOption } from '../wire/stream'

/**
 * - `closed`: the server didn't take the answer because the question was
 *   no longer open (answered elsewhere, cancelled, or unknown to it).
 * - `failed` / `unknown`: the answer didn't arrive, or may not have; the
 *   question stays answerable.
 */
export type AnswerState =
  | { phase: 'idle' }
  | { phase: 'sending'; answer: string }
  | { phase: 'closed' }
  | { phase: 'failed' | 'unknown'; message: string }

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

export type Asks = Store<readonly OpenAsk[]> & { answer(askId: string, text: string): Promise<void> }

export function openAsks(ports: Ports, sessionId: string, live: LiveConnection): Asks {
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

  const setState = (id: string, state: AnswerState) => {
    if (store.get().some((a) => a.id === id)) store.set(store.get().map((a) => (a.id === id ? { ...a, state } : a)))
  }

  const answer = async (id: string, text: string) => {
    const ask = store.get().find((a) => a.id === id)
    if (!ask || !ask.answerable || ask.state.phase === 'sending' || ask.state.phase === 'closed') return
    setState(id, { phase: 'sending', answer: text })
    const r = await answerQuestion(ports, sessionId, id, text)
    if (r.ok && r.value.accepted) remove(id)
    else if (r.ok) {
      gone.add(id)
      setState(id, { phase: 'closed' })
    } else setState(id, { phase: r.error.kind === 'unknown' ? 'unknown' : 'failed', message: r.error.message })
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
    answer,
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
