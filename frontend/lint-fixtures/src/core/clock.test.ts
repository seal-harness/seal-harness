import { it, vi } from 'vitest'

it('lets promises settle, but never sleeps', async () => {
  await new Promise((done) => setTimeout(done))
  await new Promise((done) => setTimeout(done, 0))
  await new Promise((done) => setTimeout(done, 50)) // expect: no-fixed-wait
  vi.useFakeTimers()
  document.body.click() // expect: no-restricted-globals
})
