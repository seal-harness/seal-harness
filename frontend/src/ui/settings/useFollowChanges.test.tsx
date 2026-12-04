import { renderHook } from '@testing-library/react'
import type { ReactNode } from 'react'
import type { ConnState } from '../../core/connection/socket'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import type { Frame } from '../../core/wire/stream'
import { LiveProvider } from '../bind/live'
import { useFollowChanges } from './useFollowChanges'

it('loads the list again when the gateway says providers changed, not when the window gets focus back', () => {
  const fns = new Set<(f: Frame) => void>()
  const live = { onFrame: (fn: (f: Frame) => void) => (fns.add(fn), () => { fns.delete(fn) }), state: createStore<ConnState>({ s: 'live' }) } as unknown as LiveConnection
  const push = (f: Frame) => fns.forEach((fn) => fn(f))
  let n = 0
  const list = { refresh: () => { n += 1 } }
  const wrapper = ({ children }: { children: ReactNode }) => <LiveProvider live={live}>{children}</LiveProvider>
  const { unmount } = renderHook(() => useFollowChanges('providers', list), { wrapper })
  window.dispatchEvent(new Event('focus'))
  expect(n).toBe(0)
  push({ type: 'changed', what: 'providers' })
  expect(n).toBe(1)
  unmount()
  push({ type: 'changed', what: 'providers' })
  expect(n).toBe(1)
})
