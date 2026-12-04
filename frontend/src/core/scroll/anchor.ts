/**
 * The anchor: the piece of content the reader is looking at, used to put it
 * back where it was after rows above it are added, removed or resized.
 * Pure geometry; the page measures and passes the numbers in.
 */

/** A row, or a block inside a row, in content coordinates (0 is the top of the scrolled content). */
export type Box = { key: string; top: number; height: number }

export type View = { scrollTop: number; viewHeight: number; contentHeight: number }

/** One measurement of the scrolling box and the rows in it, all taken in the same step. */
export type Layout = { view: View; boxes: readonly Box[] }

/**
 * The innermost box that contains the top edge of the view, or the first box
 * below that edge when none does.
 */
export function pickAnchor(boxes: readonly Box[], viewTop: number): Box | null {
  let inside: Box | null = null
  let below: Box | null = null
  for (const b of boxes) {
    if (b.top <= viewTop && viewTop < b.top + b.height) {
      if (!inside || b.top >= inside.top) inside = b
    } else if (b.top > viewTop && (!below || b.top < below.top)) {
      below = b
    }
  }
  return inside ?? below
}

/**
 * How far the content under `anchor` moved between the recorded tops and
 * `now`. When the anchor itself was removed, the surviving box recorded
 * nearest to it stands in. Null when nothing recorded is left.
 */
export function shiftOf(anchor: Box, before: ReadonlyMap<string, number>, now: Layout): number | null {
  let best: { distance: number; shift: number } | null = null
  for (const b of now.boxes) {
    const was = before.get(b.key)
    if (was === undefined) continue
    const distance = b.key === anchor.key ? -1 : Math.abs(was - anchor.top)
    if (!best || distance < best.distance) best = { distance, shift: b.top - was }
  }
  return best ? best.shift : null
}
