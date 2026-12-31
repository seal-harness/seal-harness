import { act, cleanup, renderHook } from '@testing-library/react'
import { useSystemTheme } from './useSystemTheme'

function fakeSystem(dark: boolean) {
  const listeners = new Set<() => void>()
  const media = {
    get matches() { return dark },
    addEventListener: (_: string, fn: () => void) => listeners.add(fn),
    removeEventListener: (_: string, fn: () => void) => listeners.delete(fn),
  }
  vi.stubGlobal('matchMedia', () => media)
  return { set(next: boolean) { dark = next; listeners.forEach((fn) => fn()) } }
}

afterEach(() => { cleanup(); vi.unstubAllGlobals() })

it('follows the system setting, including changes while open', () => {
  const system = fakeSystem(false)
  const { result } = renderHook(() => useSystemTheme())
  expect(result.current).toBe('light')
  act(() => system.set(true))
  expect(result.current).toBe('dark')
})
