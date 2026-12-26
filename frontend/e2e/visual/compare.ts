/**
 * Exact comparison of two screenshots: every pixel's red, green, blue and
 * alpha must be equal. There is no colour allowance, no special case for
 * smoothed edges, no "few enough" pixel count and no masked area.
 *
 *   node e2e/visual/compare.ts expected.png actual.png [difference.png]
 */
import { readFileSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { PNG } from 'pngjs'

export type Box = { x: number; y: number; width: number; height: number; pixels: number }

export type Comparison = {
  width: number
  height: number
  /** Both images have the same width and height. */
  sameSize: boolean
  /** Pixels that differ; with different sizes, every pixel outside the shared area counts. */
  differing: number
  /** The largest difference of one channel, 0 to 255. */
  largest: number
  /** Boxes around groups of differing pixels, largest first. */
  boxes: Box[]
  /** Changed pixels in one strong colour over a pale copy of the expected image. */
  image: Buffer
}

/** Differing pixels closer than this many pixels fall into one box. */
const CELL = 16

export function compare(expectedPng: Buffer, actualPng: Buffer): Comparison {
  const a = PNG.sync.read(expectedPng)
  const b = PNG.sync.read(actualPng)
  const width = Math.max(a.width, b.width)
  const height = Math.max(a.height, b.height)
  const out = new PNG({ width, height })
  const cols = Math.ceil(width / CELL)
  const rows = Math.ceil(height / CELL)
  const cellCount = new Uint32Array(cols * rows)
  let differing = 0
  let largest = 0
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const o = (y * width + x) * 4
      const inA = x < a.width && y < a.height
      const inB = x < b.width && y < b.height
      const ia = (y * a.width + x) * 4
      const ib = (y * b.width + x) * 4
      let delta = 255
      if (inA && inB) {
        delta = 0
        for (let c = 0; c < 4; c++) delta = Math.max(delta, Math.abs(a.data[ia + c]! - b.data[ib + c]!))
      }
      if (delta > 0) {
        differing++
        largest = Math.max(largest, delta)
        cellCount[Math.floor(y / CELL) * cols + Math.floor(x / CELL)]!++
        out.data[o] = 255; out.data[o + 1] = 0; out.data[o + 2] = 140; out.data[o + 3] = 255
      } else {
        // a pale grey copy of the expected image
        const grey = 0.299 * a.data[ia]! + 0.587 * a.data[ia + 1]! + 0.114 * a.data[ia + 2]!
        const pale = Math.round(255 - (255 - grey) * 0.25)
        out.data[o] = pale; out.data[o + 1] = pale; out.data[o + 2] = pale; out.data[o + 3] = 255
      }
    }
  }
  return {
    width, height,
    sameSize: a.width === b.width && a.height === b.height,
    differing, largest,
    boxes: boxesOf(cellCount, cols, rows, out, width, height),
    image: PNG.sync.write(out),
  }
}

/** Joins touching cells that hold differing pixels, then fits each group's box to its pixels. */
function boxesOf(cells: Uint32Array, cols: number, rows: number, img: PNG, width: number, height: number): Box[] {
  const seen = new Uint8Array(cells.length)
  const boxes: Box[] = []
  for (let start = 0; start < cells.length; start++) {
    if (!cells[start] || seen[start]) continue
    const stack = [start]
    seen[start] = 1
    let c0 = cols, c1 = -1, r0 = rows, r1 = -1, pixels = 0
    while (stack.length) {
      const i = stack.pop()!
      const cx = i % cols, cy = Math.floor(i / cols)
      c0 = Math.min(c0, cx); c1 = Math.max(c1, cx); r0 = Math.min(r0, cy); r1 = Math.max(r1, cy)
      pixels += cells[i]!
      for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) {
        const nx = cx + dx, ny = cy + dy
        if (nx < 0 || ny < 0 || nx >= cols || ny >= rows) continue
        const n = ny * cols + nx
        if (cells[n] && !seen[n]) { seen[n] = 1; stack.push(n) }
      }
    }
    // tighten to the marked pixels inside the group's cells
    let x0 = width, x1 = -1, y0 = height, y1 = -1
    for (let y = r0 * CELL; y < Math.min(height, (r1 + 1) * CELL); y++) {
      for (let x = c0 * CELL; x < Math.min(width, (c1 + 1) * CELL); x++) {
        const o = (y * width + x) * 4
        if (img.data[o] === 255 && img.data[o + 1] === 0 && img.data[o + 2] === 140) {
          x0 = Math.min(x0, x); x1 = Math.max(x1, x); y0 = Math.min(y0, y); y1 = Math.max(y1, y)
        }
      }
    }
    boxes.push({ x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1, pixels })
  }
  return boxes.sort((p, q) => q.pixels - p.pixels)
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [expected, actual, diff] = process.argv.slice(2)
  if (!expected || !actual) {
    console.error('usage: node e2e/visual/compare.ts expected.png actual.png [difference.png]')
    process.exit(2)
  }
  const r = compare(readFileSync(expected), readFileSync(actual))
  if (diff) writeFileSync(diff, r.image)
  console.log(`${r.differing} pixels differ${r.sameSize ? '' : ' (sizes differ)'}, largest ${r.largest}/255`)
  r.boxes.slice(0, 10).forEach((b) => console.log(`  ${b.pixels} px in ${b.width}x${b.height} at ${b.x},${b.y}`))
  process.exit(r.differing ? 1 : 0)
}
