import { act, cleanup, renderHook } from '@testing-library/react'
import { useNarrow, useSlim } from './useNarrow'

/** A window whose width can change; each query matches by its max-width. */
function fakeWindow(width: number) {
  const listeners = new Set<() => void>()
  vi.stubGlobal('matchMedia', (query: string) => {
    const max = Number(/max-width:\s*([\d.]+)px/.exec(query)?.[1])
    return {
      get matches() { return width <= max },
      addEventListener: (_: string, fn: () => void) => listeners.add(fn),
      removeEventListener: (_: string, fn: () => void) => listeners.delete(fn),
    }
  })
  return { resize(next: number) { width = next; listeners.forEach((fn) => fn()) } }
}

afterEach(() => { cleanup(); vi.unstubAllGlobals() })

it('is wide from 1100 px, narrow below, and slim below 800 px, following the window', () => {
  const win = fakeWindow(1440)
  const { result } = renderHook(() => ({ narrow: useNarrow(), slim: useSlim() }))
  expect(result.current).toEqual({ narrow: false, slim: false })
  act(() => win.resize(1100))
  expect(result.current).toEqual({ narrow: false, slim: false })
  act(() => win.resize(1099))
  expect(result.current).toEqual({ narrow: true, slim: false })
  act(() => win.resize(800))
  expect(result.current).toEqual({ narrow: true, slim: false })
  // 200% zoom on a 1440 px screen
  act(() => win.resize(720))
  expect(result.current).toEqual({ narrow: true, slim: true })
})
