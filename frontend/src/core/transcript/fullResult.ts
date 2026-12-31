/**
 * The rest of a shortened tool result, loaded in parts while it is open.
 *
 *   const full = createFullPart(ports, sessionId, part)
 *   full.get()     the text held in pieces, how many bytes of how many, and the state
 *   full.open()    load the rest; opening an open one asks for nothing more
 *   full.retry()   carry on after a part failed to load
 *   full.close()   stop loading and let go of everything but the preview
 *
 * A server that lists `previews` sends a tool-result part longer than it was
 * asked for as its first bytes, with its full size and where it is. Opened,
 * the rest is asked for one part at a time, each at most PART_BYTES, from
 * where the held text ends, until the server says there is nothing after it.
 * A part is used only when it answers the latest open and starts where the
 * held text ends, so a late or repeated answer never doubles or misplaces
 * text.
 */

import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { Result } from '../api/client'
import { getOutputSlice, getResultSlice, type PartRef, type ResultSlice } from './load'

/** A tool-result part as shown: its text, and where the rest is when it was shortened. */
export type ResultPart = { text: string; more: { ref: PartRef; totalBytes: number } | null }

export type ShortenedPart = ResultPart & { more: NonNullable<ResultPart['more']> }

export type FullPart = {
  /**
   * The text held, in order. Every piece but the last ends with a line end,
   * so each can be drawn as a block of its own and a new part only adds
   * blocks; the last holds the line still coming in.
   */
  pieces: readonly string[]
  /** Bytes held. */
  loaded: number
  totalBytes: number
  /** `closed`: only the preview is held. */
  state: 'closed' | 'loading' | 'done' | 'failed'
}

export const utf8Bytes = (s: string): number => new TextEncoder().encode(s).length

/** `pieces` with `text` added, kept as whole lines plus the line still coming in. */
export function appendText(pieces: readonly string[], text: string): string[] {
  const head = pieces.slice(0, -1)
  const joined = (pieces[pieces.length - 1] ?? '') + text
  const cut = joined.lastIndexOf('\n') + 1
  return cut > 0 ? [...head, joined.slice(0, cut), joined.slice(cut)] : [...head, joined]
}

type PagedPart = Store<FullPart> & {
  open(): void
  retry(): void
  close(): void
}

function createPagedPart(
  fetch: (offset: number) => Promise<Result<ResultSlice>>,
  previewText: string,
  initialLoaded: number,
  totalBytes: number,
): PagedPart {
  const preview: FullPart = { pieces: appendText([], previewText), loaded: initialLoaded, totalBytes, state: 'closed' }
  const store = createStore<FullPart>(preview)
  // Each open counts up, so an answer to an earlier one is dropped.
  let opened = 0
  let asking = false

  const ask = () => {
    const held = store.get()
    if (asking || held.state !== 'loading') return
    asking = true
    const mine = opened
    const offset = held.loaded
    void fetch(offset).then((r) => {
      if (mine !== opened) return
      asking = false
      const now = store.get()
      if (now.state !== 'loading' || now.loaded !== offset) return
      const next = r.ok ? r.value.nextOffset : null
      if (!r.ok || r.value.offset !== offset || (next !== null && next <= offset)) {
        store.set({ ...now, state: 'failed' })
        return
      }
      store.set({ pieces: appendText(now.pieces, r.value.text), loaded: next ?? r.value.totalBytes, totalBytes: r.value.totalBytes, state: next === null ? 'done' : 'loading' })
      ask()
    })
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    open() {
      if (store.get().state !== 'closed') return
      store.set({ ...preview, state: preview.loaded >= totalBytes ? 'done' : 'loading' })
      ask()
    },
    retry() {
      if (store.get().state !== 'failed') return
      store.set({ ...store.get(), state: 'loading' })
      ask()
    },
    close() {
      opened++
      asking = false
      store.set(preview)
    },
  }
}

export function createFullPart(ports: Ports, sessionId: string, part: ShortenedPart, initialLoaded?: number): PagedPart {
  const { ref, totalBytes } = part.more
  const loaded = initialLoaded ?? utf8Bytes(part.text)
  return createPagedPart(
    (offset) => getResultSlice(ports, sessionId, ref, offset),
    part.text,
    loaded,
    totalBytes,
  )
}

/** A tool-output log file, paged from byte zero through the tool-output route. */
export function createOutputPart(ports: Ports, sessionId: string, file: string, totalBytes: number): PagedPart {
  return createPagedPart(
    (offset) => getOutputSlice(ports, sessionId, file, offset),
    '',
    0,
    totalBytes,
  )
}
