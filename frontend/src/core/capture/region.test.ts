import { dragRect, toFramePixels, type Box, type Size } from './region'

const frame: Size = { width: 1240, height: 480 }

it('gives a positive rectangle whichever way the drag went', () => {
  expect(dragRect({ x: 400, y: 300 }, { x: 100, y: 100 }, { width: 800, height: 600 })).toEqual({ x: 100, y: 100, width: 300, height: 200 })
  expect(dragRect({ x: 100, y: 100 }, { x: 400, y: 300 }, { width: 800, height: 600 })).toEqual({ x: 100, y: 100, width: 300, height: 200 })
  expect(dragRect({ x: 400, y: 100 }, { x: 100, y: 300 }, { width: 800, height: 600 })).toEqual({ x: 100, y: 100, width: 300, height: 200 })
})

it('clamps to the image and refuses a press that never moved or is too small', () => {
  const bounds = { width: 800, height: 600 }
  expect(dragRect({ x: -50, y: -50 }, { x: 1000, y: 1000 }, bounds)).toEqual({ x: 0, y: 0, width: 800, height: 600 })
  expect(dragRect({ x: 10, y: 10 }, { x: 10, y: 10 }, bounds)).toBeNull()
  expect(dragRect({ x: 10, y: 10 }, { x: 12, y: 12 }, bounds)).toBeNull()
  expect(dragRect({ x: 10, y: 10 }, { x: 13, y: 13 }, bounds, 4)).toBeNull()
  expect(dragRect({ x: 10, y: 10 }, { x: 20, y: 20 }, bounds, 4)).toEqual({ x: 10, y: 10, width: 10, height: 10 })
})

it('bounded property: the rectangle is always inside the bounds and positive', () => {
  let seed = 7
  const next = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff
  const bounds = { width: 800, height: 600 }
  for (let i = 0; i < 500; i++) {
    const a = { x: Math.floor(next() * 1200) - 200, y: Math.floor(next() * 900) - 150 }
    const b = { x: Math.floor(next() * 1200) - 200, y: Math.floor(next() * 900) - 150 }
    const r = dragRect(a, b, bounds)
    if (r === null) continue
    expect(r.width).toBeGreaterThan(0)
    expect(r.height).toBeGreaterThan(0)
    expect(r.x).toBeGreaterThanOrEqual(0)
    expect(r.y).toBeGreaterThanOrEqual(0)
    expect(r.x + r.width).toBeLessThanOrEqual(bounds.width)
    expect(r.y + r.height).toBeLessThanOrEqual(bounds.height)
  }
})

it('maps the displayed box to frame pixels, halving on a 2× display', () => {
  const shown: Box = { left: 0, top: 0, width: 620, height: 240 }
  expect(toFramePixels({ x: 100, y: 50, width: 310, height: 120 }, shown, frame)).toEqual({ x: 200, y: 100, width: 620, height: 240 })
  expect(toFramePixels({ x: 0, y: 0, width: 620, height: 240 }, shown, frame)).toEqual({ x: 0, y: 0, width: 1240, height: 480 })
})

it('is the identity when the displayed box equals the frame (no scaling)', () => {
  const shown: Box = { left: 0, top: 0, width: frame.width, height: frame.height }
  const r = { x: 10, y: 20, width: 300, height: 150 }
  expect(toFramePixels(r, shown, frame)).toEqual(r)
})

it('maps an offset box to the pixel under the pointer, whatever its left and top say', () => {
  // A frame shown at half size, sitting 40px in from the left and 25px down.
  const shown: Box = { left: 40, top: 25, width: 620, height: 240 }
  // The pointer was at (140, 75) on screen — 100×50 inside the box.
  const local = { x: 100, y: 50, width: 310, height: 120 }
  const out = toFramePixels(local, shown, frame)
  expect(out).toEqual({ x: 200, y: 100, width: 620, height: 240 })
  // The origin is the caller's to subtract: a wrongly-translated rect would not match.
  expect(toFramePixels({ x: 140, y: 75, width: 310, height: 120 }, shown, frame)).not.toEqual(out)
})

it('leaves the rectangle untouched when the image has no size yet', () => {
  const r = { x: 10, y: 20, width: 30, height: 40 }
  expect(toFramePixels(r, { left: 0, top: 0, width: 0, height: 0 }, frame)).toBe(r)
})

it('bounded property: a mapped rectangle never exceeds the frame', () => {
  let seed = 11
  const next = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff
  for (let i = 0; i < 300; i++) {
    const w = 100 + Math.floor(next() * 1400)
    const h = 100 + Math.floor(next() * 900)
    const shown: Box = { left: Math.floor(next() * 40), top: Math.floor(next() * 40), width: w, height: h }
    const r = dragRect({ x: 0, y: 0 }, { x: w, y: h }, { width: w, height: h })!
    const out = toFramePixels(r, shown, frame)
    expect(out.x).toBeGreaterThanOrEqual(0)
    expect(out.y).toBeGreaterThanOrEqual(0)
    expect(out.x + out.width).toBeLessThanOrEqual(frame.width)
    expect(out.y + out.height).toBeLessThanOrEqual(frame.height)
  }
})
