/**
 * The session's sub-agents panel: what the session started, how each is
 * doing, and the two actions a row offers.
 *
 *   const p = openAgentsPanel(ports, sessionId)
 *   p.get()                      the list, or why it is not there
 *   p.refresh()                  fetches again
 *   const stop = p.watch(live)   refetches when a child's state changes
 *
 * The state words come from the gateway, which is the only side that holds
 * both the child's stored record and its live registry entry. This module
 * groups rows and counts them; it never decides what a row's state MEANS.
 */

import { againSubagent, listSubagents, stopSubagent, type Subagent } from '../api/subagents'
import type { ApiError, Result } from '../api/client'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { Frame } from '../wire/stream'
import { problemOf } from '../files/problem'

/**
 * The tally the button shows.
 *
 * `stopped` is counted as `failed`, because the frozen requirement closes the
 * counters at three and says a person is not asked to tell a provider timeout
 * from a provider error. The design proposes a fourth figure so the operator's
 * own Stop is not shown as a fault; that is a change to done-when 2 and is
 * waiting on sign-off. Until it is taken this keeps the frozen rule — and it is
 * one function, so taking the decision is a one-line change here plus its test,
 * not a rewrite.
 *
 * The invariant that must always hold: counters + unknown = rows.
 */
export type Tally = {
  running: number
  done: number
  failed: number
  /** Rows the gateway could not settle a state for (no readable record). */
  unknown: number
  /** How many of `failed` are the operator's own Stop. Counted in failed. */
  stopped: number
}

export function tally(agents: Subagent[]): Tally {
  const t: Tally = { running: 0, done: 0, failed: 0, unknown: 0, stopped: 0 }
  for (const a of agents) {
    switch (a.state) {
      case 'starting':
      case 'running':
        t.running += 1
        break
      case 'done':
        t.done += 1
        break
      case 'failed':
        t.failed += 1
        break
      case 'stopped':
        t.stopped += 1
        t.failed += 1
        break
      case null:
        t.unknown += 1
        break
    }
  }
  return t
}

/** The two groups the panel shows, Running first, each newest-started first. */
export type Groups = { running: Subagent[]; finished: Subagent[] }

export function group(agents: Subagent[]): Groups {
  const byStart = (a: Subagent, b: Subagent) => b.startedAt.localeCompare(a.startedAt)
  const isRunning = (a: Subagent) => a.state === 'starting' || a.state === 'running'
  return {
    running: agents.filter(isRunning).sort(byStart),
    finished: agents.filter((a) => !isRunning(a)).sort(byStart),
  }
}

/**
 * Nest a row under the agent that started it.
 *
 * `depth` orders the whole list shallowest-first and a parent always precedes
 * its children, so one pass places each row under the parent it descends from.
 * A row whose parent is not in the list (a truncated list, or a parent whose
 * record was never written) is shown at the top level rather than dropped: it
 * ran, and hiding it would be worse than showing it un-nested.
 */
export type Nested = { row: Subagent; children: Nested[] }

export function nest(agents: Subagent[]): Nested[] {
  const byChild = new Map<string, Nested>()
  for (const a of agents) byChild.set(a.childSession, { row: a, children: [] })
  const roots: Nested[] = []
  for (const a of agents) {
    const node = byChild.get(a.childSession)
    if (node === undefined) continue
    const parent = byChild.get(a.parentSession)
    if (parent === undefined) roots.push(node)
    else parent.children.push(node)
  }
  return roots
}

export type PanelState =
  | { phase: 'loading' }
  | { phase: 'failed'; message: string }
  | { phase: 'ready'; agents: Subagent[]; truncated: boolean }

export type AgentsPanel = Store<PanelState> & {
  refresh(): void
  stop(childSession: string): Promise<Result<unknown>>
  again(childSession: string): Promise<Result<unknown>>
  watch(live: { onFrame(fn: (f: Frame) => void): () => void }): () => void
}

/** Worded as on the Files page; the gateway's own text can name hosts, keys and paths. */
const message = (e: ApiError) => problemOf(e).text

export function openAgentsPanel(ports: Ports, sessionId: string): AgentsPanel {
  const store = createStore<PanelState>({ phase: 'loading' })
  let seq = 0

  const refresh = () => {
    const mine = ++seq
    // Whatever is shown stays while the next answer is in flight: a refetch on
    // every child's state change must not blank the panel.
    void listSubagents(ports, sessionId).then((r) => {
      if (mine !== seq) return
      store.update(() =>
        r.ok
          ? { phase: 'ready', agents: r.value.agents, truncated: r.value.truncated }
          : { phase: 'failed', message: message(r.error) },
      )
    })
  }

  const afterAction = async (p: Promise<Result<unknown>>): Promise<Result<unknown>> => {
    const r = await p
    // Either action changes the list (a stop settles a row, an again adds one),
    // so re-read rather than patch a guess into place.
    refresh()
    return r
  }

  refresh()
  return {
    get: store.get,
    subscribe: store.subscribe,
    refresh,
    stop: (childSession) => afterAction(stopSubagent(ports, sessionId, childSession)),
    again: (childSession) => afterAction(againSubagent(ports, sessionId, childSession)),
    watch: (live) => live.onFrame((f) => {
      // The gateway sends these keyed on the CHILD's session; they carry a kind,
      // not a state, so the answer is always "read it again".
      if (f.type === 'activity' && (f.activity.kind === 'subagent-changed' || f.activity.kind === 'subagent-settled')) {
        refresh()
      }
    }),
  }
}
