import { afterEach, describe, expect, it } from 'vitest'
import { startSampler, worstDrift } from './sampler'

const frame = () => new Promise<void>((r) => requestAnimationFrame(() => r()))
const task = () => new Promise<void>((r) => setTimeout(r, 0))

let box: HTMLDivElement

function setup() {
  box = document.createElement('div')
  box.style.cssText = 'height:300px;overflow-y:auto;overflow-anchor:none'
  box.innerHTML = '<div id="content"><div id="spacer"></div><div style="height:2000px" id="mark">mark</div></div>'
  document.body.append(box)
  box.scrollTop = 500
}
afterEach(() => box.remove())

const markTop = () => box.querySelector('#mark')!.getBoundingClientRect().top - box.getBoundingClientRect().top
const spacer = () => box.querySelector<HTMLElement>('#spacer')!

/** Starts sampling, runs `act`, and returns the worst drift of the mark. */
async function drift(act: () => Promise<void> | void): Promise<number> {
  await frame()
  const from = markTop()
  const s = startSampler(markTop)
  await s.frames(2)
  await act()
  await s.frames(4)
  return worstDrift(s.stop(), from)
}

/** Moves the view by `px` for exactly one drawn frame. */
const jumpForOneFrame = (px: number) => async () => {
  await new Promise<void>((done) =>
    requestAnimationFrame(() => {
      box.scrollTop += px
      requestAnimationFrame(() => {
        box.scrollTop -= px
        done()
      })
    }),
  )
}

describe('frame position sampler', () => {
  it('reports a 40 px jump that lasts one frame', async () => {
    setup()
    expect(await drift(jumpForOneFrame(40))).toBeGreaterThanOrEqual(39)
  })

  it('reports a 2 px jump that lasts one frame', async () => {
    setup()
    expect(await drift(jumpForOneFrame(2))).toBeGreaterThanOrEqual(1.5)
  })

  it('reports a correction made one frame late', async () => {
    setup()
    const d = await drift(async () => {
      await task()
      spacer().style.height = '30px'
      await new Promise<void>((done) =>
        requestAnimationFrame(() =>
          requestAnimationFrame(() => {
            box.scrollTop += 30
            done()
          }),
        ),
      )
    })
    expect(d).toBeGreaterThanOrEqual(29)
  })

  it('does not report a correction made before the frame is drawn', async () => {
    setup()
    const ro = new ResizeObserver(() => {
      if (spacer().style.height === '30px' && box.scrollTop === 500) box.scrollTop = 530
    })
    ro.observe(box.querySelector('#content')!)
    const d = await drift(async () => {
      await task()
      spacer().style.height = '30px'
    })
    ro.disconnect()
    expect(d).toBeLessThanOrEqual(0.5)
  })
})
