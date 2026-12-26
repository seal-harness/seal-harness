/**
 * Seeded transcript rows for the scroll test page. A row's look depends only
 * on the seed and its age (0 is the newest), so the newest rows of a short
 * and a long transcript are identical and older rows can be made on demand.
 */

export type GenRow = {
  key: string
  age: number
  /** Heights in px of the blocks the row is made of, top to bottom. */
  blocks: number[]
}

export const LINE = 20
const BLOCK_MAX = 240

function mix(seed: number, n: number): () => number {
  let s = (Math.imul(seed ^ 0x9e3779b9, 0x85ebca6b) ^ Math.imul(n + 1, 0xc2b2ae35)) >>> 0
  return () => {
    s = (s + 0x6d2b79f5) >>> 0
    let t = s
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

/** Total height of a row, from one line up to five screens of `screen` px. */
function rowHeight(rand: () => number, screen: number): number {
  const r = rand()
  if (r < 0.6) return LINE * (1 + Math.floor(rand() * 3))
  if (r < 0.9) return LINE * (4 + Math.floor(rand() * 16))
  if (r < 0.98) return Math.round(LINE * 4 + rand() * screen)
  return Math.round(screen + rand() * screen * 4)
}

export function makeRow(seed: number, age: number, screen = 600): GenRow {
  const rand = mix(seed, age)
  let left = rowHeight(rand, screen)
  const blocks: number[] = []
  while (left > 0) {
    const h = Math.min(left, BLOCK_MAX)
    blocks.push(h)
    left -= h
  }
  return { key: `r${age}`, age, blocks }
}

/** `count` rows, oldest first. */
export function generate(seed: number, count: number, screen = 600): GenRow[] {
  const rows: GenRow[] = []
  for (let age = count - 1; age >= 0; age--) rows.push(makeRow(seed, age, screen))
  return rows
}
