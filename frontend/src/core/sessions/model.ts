/**
 * A session's model, its context window and its age, as the session page
 * shows them.
 */

/** One plain word: no spaces, and not an option (a leading dash). */
const WORD = /^[^\s-]\S*$/

/**
 * The command that changes a session's model for its next turns. The gateway
 * saves the change with the session and notes it in the transcript. Null
 * when a name could not be passed as one word.
 */
export function modelCommand(provider: string, model: string): string | null {
  if (!WORD.test(provider) || !WORD.test(model)) return null
  return `/model use ${provider} ${model}`
}

export const sessionModelKey = (provider: string, model: string) => `${provider}/${model}`

/** "30", "8.2k", "128k". */
export function compactCount(n: number): string {
  if (n < 1000) return String(n)
  let shown = Math.round(n / 100) / 10
  let unit = 'k'
  for (const next of ['M', 'B']) {
    if (shown < 1000) break
    shown = Math.round(shown / 100) / 10
    unit = next
  }
  return `${Number.isInteger(shown) ? shown.toFixed(0) : shown.toFixed(1)}${unit}`
}

/** "30 / 8.2k (0%)": the last request's size against the model's context window; only the size when the window is unknown. */
export function contextText(used: number, window: number): string {
  if (window <= 0) return `${compactCount(used)} used`
  return `${compactCount(used)} / ${compactCount(window)} (${Math.round((used / window) * 100)}%)`
}

/** "01:05", "01:02:05"; empty when unknown. */
export function elapsedText(ms: number): string {
  if (Number.isNaN(ms)) return ''
  const total = Math.floor(Math.max(0, ms) / 1000)
  const pad = (n: number) => String(n).padStart(2, '0')
  const h = Math.floor(total / 3600)
  const mm = `${pad(Math.floor((total % 3600) / 60))}:${pad(total % 60)}`
  return h > 0 ? `${pad(h)}:${mm}` : mm
}
