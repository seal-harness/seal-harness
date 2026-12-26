import type { ConnState } from '../connection/socket'
import type { Store } from '../store'
import type { Frame } from '../wire/stream'

/** The areas the gateway names in a `changed` frame. */
export type ChangedArea = Extract<Frame, { type: 'changed' }>['what']

/** The part of the live connection a settings list follows. */
export type ChangeFeed = { onFrame(fn: (f: Frame) => void): () => void; state: Store<ConnState> }

/** Calls `refresh` each time the connection is live again after it was not. Returns the function that stops. */
export function followReconnects(live: Pick<ChangeFeed, 'state'>, refresh: () => void): () => void {
  let wasLive = live.state.get().s === 'live'
  return live.state.subscribe(() => {
    const isLive = live.state.get().s === 'live'
    if (isLive && !wasLive) refresh()
    wasLive = isLive
  })
}

/**
 * Calls `refresh` when the gateway says `area` changed, and once after a
 * reconnect, since changes made while disconnected were never sent. Never
 * on a timer. Returns the function that stops following.
 */
export function followChanges(live: ChangeFeed, area: ChangedArea, refresh: () => void): () => void {
  const offFrames = live.onFrame((f) => { if (f.type === 'changed' && f.what === area) refresh() })
  const offState = followReconnects(live, refresh)
  return () => { offFrames(); offState() }
}
