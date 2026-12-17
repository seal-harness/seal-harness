/**
 * The status bar's tool-call figures: the share of the session's tool calls
 * that succeeded and the share that failed, written as whole percentages.
 *
 * The counts come from the gateway (`SessionInfo.toolCalls`), summed over the
 * whole session's entries, so they never depend on how much of the transcript
 * a browser has loaded. Only the arithmetic is here.
 */

/** The counts the gateway sends, or null when it sent none. */
export type ToolCalls = { ok: number; failed: number }

export type Share = {
  /** "97%", "100%", "0%", "<1%", ">99%". */
  text: string
  /** The share and the counts behind it, for the figure's tooltip. */
  title: string
}

export type ToolCallFigures = { ok: Share; failed: Share; total: number }

/**
 * "97%", "100%", "0%", "<1%", ">99%".
 *
 * Whole numbers. A share that is not zero but rounds to none reads `<1%`, and
 * one that is not the whole but rounds to all of it reads `>99%` — a non-zero
 * count never reads as `0%`, and a real failure never reads as `100%`
 * succeeded. The two percentages are rounded independently, so they can add
 * to 99, 100 or 101.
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

/** Both figures and their tooltips, or null when no call was counted. */
export function toolCallFigures(t: ToolCalls | null): ToolCallFigures | null {
  if (t === null) return null
  const total = t.ok + t.failed
  if (total <= 0) return null
  const share = (n: number, what: string): Share => {
    const pct = shareText(n, total)
    return { text: pct, title: `${pct} of tool calls ${what} (${n} of ${total})` }
  }
  return { ok: share(t.ok, 'succeeded'), failed: share(t.failed, 'failed'), total }
}
