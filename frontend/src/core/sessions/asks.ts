/**
 * One session's open questions, as its page shows them.
 *
 *   const asks = openAsks(ports, sessionId, live)
 *   asks.get()        the open questions, oldest first
 *   asks.subscribe(fn)
 *   asks.answer(id, text)   answers an open question; its `state` shows how it went
 *   asks.decide(id, scope)  decides an open approval: once, for_session, always or rejected
 *   asks.cancel(id)         cancels an open question; the agent hears it was cancelled
 *
 * The list is loaded when the first subscriber arrives, and again each
 * time the live connection catches up on missed updates, and kept up to
 * date from the live stream's `ask` and `ask_resolved` frames for this
 * session. Frames are followed only while something subscribes.
 *
 * Those frames only reach the session the connection is focused on, and the
 * focus moves to a session only once its transcript has loaded, so a
 * question asked in between is neither in the first list nor sent as a
 * frame. Every page does get the session's `needs-you` count, so when it
 * says the session waits on more than is shown, the list is read again.
 *
 * An approval (`gate`) is a question the gateway asks before a tool runs.
 * It is decided with a scope, never with text, and says which tool would run
 * with what input.
 */

import { answerQuestion, cancelQuestion, decideApproval, getQuestions, type ApprovalScope } from '../api/questions'
import { HIDDEN } from '../transcript/tools'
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

/** What an approval would allow. */
export type Approval = {
  /** The tool that waits to run. */
  tool: string
  /** Its input, laid out to read; null for a tool that handles secrets, or when the gateway's text could not be read. */
  input: string | null
}

export type OpenAsk = {
  id: string
  question: string
  options: readonly AskOption[]
  /** Set on an approval: decided with `decide`, never answered with text. */
  approval: Approval | null
  state: AnswerState
}

const IDLE: AnswerState = { phase: 'idle' }

/** The `answer` of a question's state while its cancel is on the way. */
export const CANCELLING = '\u0000cancel'

/** The gateway asks an approval as `Allow <TOOL> <input as JSON>? [y/N] `. */
const GATE = /^Allow (\S+) (.*)\? \[y\/N\]\s*$/s

/** The tool and input an approval's text names; the whole text as the input when it has another shape. */
export function approvalOf(question: string): Approval {
  const m = GATE.exec(question)
  if (!m) return { tool: 'a tool', input: question.trim() || null }
  const tool = m[1]!
  if (HIDDEN.has(tool)) return { tool, input: null }
  try {
    return { tool, input: JSON.stringify(JSON.parse(m[2]!), null, 2) }
  } catch {
    return { tool, input: m[2]! }
  }
}

function toOpen(a: Ask): OpenAsk {
  const approval = a.kind === 'gate' ? approvalOf(a.question) : null
  return { id: a.id, question: a.question, options: approval ? [] : a.options, approval, state: IDLE }
}

export type Asks = Store<readonly OpenAsk[]> & {
  answer(askId: string, text: string): Promise<void>
  decide(askId: string, scope: ApprovalScope): Promise<void>
  cancel(askId: string): Promise<void>
}

export function openAsks(ports: Ports, sessionId: string, live: LiveConnection): Asks {
  const store = createStore<readonly OpenAsk[]>([])
  // Questions resolved while this page was open; a late list never brings them back.
  const gone = new Set<string>()
  let loading = false
  let listeners = 0
  let offFrames: (() => void) | null = null
  let offCatchUp: (() => void) | null = null
  // Questions that arrived as frames while the list was being read again.
  let arrived: Set<string> | null = null

  /**
   * The server's list replaces what is shown: questions it no longer has are
   * gone, unless one arrived as a frame while the list was being read.
   */
  const reconcile = (asks: readonly Ask[], keep: ReadonlySet<string>) => {
    const listed = new Set(asks.map((a) => a.id))
    const kept = store.get().filter((a) => listed.has(a.id) || keep.has(a.id))
    if (kept.length !== store.get().length) store.set(kept)
    add(asks)
  }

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

  /** Sends a reply to an open question or approval, unless one is on its way or it is closed. */
  const reply = async (id: string, approval: boolean, text: string, send: () => ReturnType<typeof answerQuestion>) => {
    const ask = store.get().find((a) => a.id === id)
    if (!ask || (ask.approval !== null) !== approval || ask.state.phase === 'sending' || ask.state.phase === 'closed') return
    setState(id, { phase: 'sending', answer: text })
    const r = await send()
    if (r.ok && r.value.accepted) remove(id)
    else if (r.ok) {
      gone.add(id)
      setState(id, { phase: 'closed' })
    } else setState(id, { phase: r.error.kind === 'unknown' ? 'unknown' : 'failed', message: r.error.message })
  }
  const answer = (id: string, text: string) => reply(id, false, text, () => answerQuestion(ports, sessionId, id, text))
  const decide = (id: string, scope: ApprovalScope) => reply(id, true, scope, () => decideApproval(ports, sessionId, id, scope))
  const cancel = (id: string) => reply(id, false, CANCELLING, async () => {
    const r = await cancelQuestion(ports, sessionId, id)
    return r.ok ? { ok: true as const, value: { accepted: r.value.cancelled } } : r
  })

  /** Reads the list again; it replaces what is shown, keeping questions that arrive meanwhile. */
  const reload = () => {
    const mine = new Set<string>()
    arrived = mine
    void getQuestions(ports, sessionId).then((r) => {
      if (arrived === mine) arrived = null
      if (r.ok) reconcile(r.value, mine)
    })
  }

  const start = () => {
    offFrames = live.onFrame((f) => {
      // `ask_resolved` is broadcast exactly once, to whatever sockets are delivering
      // at that instant. A page whose stream was still starting never hears it and
      // would offer a question that no longer exists for ever. The `lists` snapshot
      // is re-sent on every change and is authoritative about what is waiting, so a
      // snapshot that no longer lists this session as needing you is a second,
      // always-present signal — but it may only drop cards the person did not act on
      // here: a card answered or cancelled from THIS page goes to `closed` and stays
      // on screen saying it is no longer open, which is the behaviour that path
      // promises. `lists` is global (no `sessionId`), so it is handled first.
      if (f.type === 'lists') {
        if (f.needsYouSessionIds.includes(sessionId)) return
        const all = store.get()
        const kept = all.filter((a) => a.state.phase === 'closed' || a.state.phase === 'sending')
        if (kept.length !== all.length) {
          // Remember only the cards being dropped, so a re-listed question can come
          // back and the ones we keep are not marked gone.
          all.filter((a) => !kept.includes(a)).forEach((a) => gone.add(a.id))
          store.set(kept)
        }
        return
      }
      if (!('sessionId' in f) || f.sessionId !== sessionId) return
      if (f.type === 'ask') {
        arrived?.add(f.ask.id)
        add([f.ask])
      } else if (f.type === 'ask_resolved') remove(f.askId)
      else if (f.type === 'activity' && f.activity.kind === 'needs-you') {
        if (f.activity.questions + f.activity.approvals > store.get().length) reload()
      }
    })
    offCatchUp = live.onCatchUp((id) => {
      if (id === sessionId) reload()
    })
    if (loading) return
    loading = true
    void getQuestions(ports, sessionId).then((r) => { if (r.ok) add(r.value) })
  }

  return {
    get: store.get,
    answer,
    decide,
    cancel,
    subscribe(fn) {
      if (listeners++ === 0) start()
      const off = store.subscribe(fn)
      return () => {
        off()
        if (--listeners === 0) {
          offFrames?.()
          offFrames = null
          offCatchUp?.()
          offCatchUp = null
        }
      }
    },
  }
}
