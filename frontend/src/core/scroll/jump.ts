/**
 * How the jump to the latest message moves. It starts at most two screens
 * above the end, so a long conversation doesn't make it take longer, and
 * every step aims at the end as it is now, so text arriving meanwhile is
 * still reached. Pure; the page measures and sets the position.
 */

/** How long the animated part takes, in ms. */
export const JUMP_MS = 300

/** Where the jump starts: the reader's position, or two screens above the end when that is further. */
export function jumpStart(scrollTop: number, end: number, viewHeight: number): number {
  return Math.max(scrollTop, end - 2 * viewHeight)
}

/**
 * The position `elapsed` ms into a jump from `from` towards `end`, the end
 * as it is now. Null once the jump is over: then the end itself is the
 * place to be.
 */
export function jumpPosition(from: number, end: number, elapsed: number, ms = JUMP_MS): number | null {
  if (elapsed >= ms || from >= end) return null
  const t = Math.max(0, elapsed) / ms
  const eased = 1 - (1 - t) ** 3
  return from + (end - from) * eased
}
