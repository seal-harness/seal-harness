import { it } from 'vitest'

it('waits for conditions only', async () => {
  await new Promise((r) => setTimeout(r))
  await new Promise((r) => setTimeout(r, 200)) // expect: no-fixed-wait
  await new Promise((r) => window.setTimeout(r, 200)) // expect: no-fixed-wait
  const el = document.createElement('div')
  el.innerHTML = '<p>fixture DOM is fine in a test</p>'
})
