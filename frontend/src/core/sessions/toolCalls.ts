/**
 * The status bar's tool-call figures: how many of the session's tool calls
 * succeeded and how many failed.
 *
 * The counts come from the gateway (`SessionInfo.toolCalls`), summed over the
 * whole session's entries, so they never depend on how much of the transcript
 * a browser has loaded. Only the presentation is here.
 */

/** The counts the gateway sends, or null when it sent none. */
export type ToolCalls = { ok: number; failed: number }

export type ToolCount = {
  /** The count itself: "33". */
  text: string
  /** The count, what it counts, and the share behind it, for the tooltip. */
  title: string
}

export type ToolCallFigures = { ok: ToolCount; failed: ToolCount; total: number }

/**
 * "97%", "100%", "0%", "<1%", ">99%".
 *
 * Whole numbers. A share that is not zero but rounds to none reads `<1%`, and
 * one that is not the whole but rounds to all of it reads `>99%` — a non-zero
 * count never reads as `0%`, and a real failure never reads as `100%`
 * succeeded. The two shares are rounded independently, so they can add to 99,
 * 100 or 101. The figures show the counts themselves; this is what the
 * tooltip adds, and what keeps the two comparable once the counts grow.
 */
export function shareText(n: number, total: number): string {
  if (total <= 0) return '0%'
  if (n <= 0) return '0%'
  if (n >= total) return '100%'
  const p = Math.round((n / total) * 100)
  if (p === 0) return '<1%'
  if (p === 100) return '>99%'
  return `${p}%`
}

/** Both counts and their tooltips, or null when no call was counted. */
export function toolCallFigures(t: ToolCalls | null): ToolCallFigures | null {
  if (t === null) return null
  const total = t.ok + t.failed
  if (total <= 0) return null
  const count = (n: number, what: string): ToolCount => ({
    text: String(n),
    title: `${n} of ${total} tool calls ${what} (${shareText(n, total)})`,
  })
  return { ok: count(t.ok, 'succeeded'), failed: count(t.failed, 'failed'), total }
}
