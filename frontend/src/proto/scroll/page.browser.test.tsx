import { describe, expect, it } from 'vitest'
import { cleanup, render } from 'vitest-browser-react'
import { generate } from './generate'
import { ScrollLab, type LabHandle } from './page'

const frame = () => new Promise<void>((r) => requestAnimationFrame(() => r()))

async function mount(count: number): Promise<LabHandle> {
  let handle: LabHandle | undefined
  await render(<ScrollLab seed={7} rows={generate(7, count)} auto onReady={(h) => (handle = h)} />)
  for (let i = 0; i < 10; i++) await frame()
  if (!handle) throw new Error('page not ready')
  return handle
}

const elements = (h: LabHandle) => h.content.querySelectorAll('*').length

describe('scroll test page', () => {
  it('keeps the same number of elements for 1,000 and 10,000 rows', async () => {
    const small = elements(await mount(1000))
    await cleanup()
    const large = await mount(10_000)
    expect(large.range().total).toBe(10_000)
    expect(Math.abs(elements(large) - small)).toBeLessThanOrEqual(small * 0.05)
    expect(small).toBeLessThan(400)
  })

  it('stays bounded while the reader travels up through 10,000 rows', async () => {
    const h = await mount(10_000)
    let most = 0
    for (let i = 0; i < 30; i++) {
      h.scroller.scrollTop = 0
      await frame()
      await frame()
      most = Math.max(most, elements(h))
    }
    expect(h.range().start).toBeLessThan(10_000 - 100)
    expect(most).toBeLessThan(400)
  })
})
