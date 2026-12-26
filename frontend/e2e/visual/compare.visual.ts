import { expect, test } from '@playwright/test'
import { PNG } from 'pngjs'
import { compare } from './compare.ts'

/** A plain image, optionally changed by `edit`. */
function image(width: number, height: number, edit?: (data: Buffer, at: (x: number, y: number) => number) => void): Buffer {
  const png = new PNG({ width, height })
  png.data.fill(240)
  edit?.(png.data, (x, y) => (y * width + x) * 4)
  return PNG.sync.write(png)
}

test.describe('the comparer', () => {
  test('finds no difference between equal images', () => {
    const r = compare(image(40, 30), image(40, 30))
    expect(r).toMatchObject({ differing: 0, largest: 0, sameSize: true, boxes: [] })
  })

  test('counts a pixel one colour step off', () => {
    const r = compare(image(40, 30), image(40, 30, (d, at) => { d[at(7, 9) + 2] = 241 }))
    expect(r.differing).toBe(1)
    expect(r.largest).toBe(1)
    expect(r.boxes).toEqual([{ x: 7, y: 9, width: 1, height: 1, pixels: 1 }])
  })

  test('counts a difference in transparency alone', () => {
    const r = compare(image(10, 10), image(10, 10, (d, at) => { d[at(0, 0) + 3] = 254 }))
    expect(r.differing).toBe(1)
  })

  test('puts distant differences in separate boxes, largest first', () => {
    const r = compare(image(200, 100), image(200, 100, (d, at) => {
      d[at(5, 5)] = 0
      for (let x = 150; x < 160; x++) d[at(x, 80)] = 0
    }))
    expect(r.differing).toBe(11)
    expect(r.boxes).toEqual([
      { x: 150, y: 80, width: 10, height: 1, pixels: 10 },
      { x: 5, y: 5, width: 1, height: 1, pixels: 1 },
    ])
  })

  test('counts every pixel outside the shared area when sizes differ', () => {
    const r = compare(image(10, 10), image(10, 11))
    expect(r.sameSize).toBe(false)
    expect(r.differing).toBe(10)
    expect(r.largest).toBe(255)
  })

  test('draws changed pixels in a strong colour', () => {
    const r = compare(image(4, 4), image(4, 4, (d, at) => { d[at(1, 2)] = 0 }))
    const diff = PNG.sync.read(r.image)
    const at = (2 * 4 + 1) * 4
    expect([...diff.data.subarray(at, at + 4)]).toEqual([255, 0, 140, 255])
    expect(diff.data[0]).toBeGreaterThan(200)
  })
})
