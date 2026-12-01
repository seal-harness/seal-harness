import { renderHook } from '@testing-library/react'
import { useRefreshOnFocus } from './useFollowChanges'

it('loads the list again when the window gets focus back, and stops when unmounted', () => {
  let n = 0
  const list = { refresh: () => { n += 1 } }
  const { unmount } = renderHook(() => useRefreshOnFocus(list))
  window.dispatchEvent(new Event('focus'))
  expect(n).toBe(1)
  unmount()
  window.dispatchEvent(new Event('focus'))
  expect(n).toBe(1)
})
