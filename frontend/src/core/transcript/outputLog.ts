/** Parsing the reference line that starts every logged tool result. */

export type OutputRef = { file: string; bytes: number; body: string }

const REFERENCE = /^\[output \u2192 (\d{6}\.log), (\d+) bytes\]$/

/** Split a tool result's first line into its log file reference and the body. */
export function parseReferenceLine(text: string): OutputRef | null {
  const nl = text.indexOf('\n')
  const first = nl === -1 ? text : text.slice(0, nl)
  const m = REFERENCE.exec(first)
  if (m === null) return null
  const file = m[1]
  const rawBytes = m[2]
  if (file === undefined || rawBytes === undefined) return null
  const bytes = Number(rawBytes)
  if (!Number.isSafeInteger(bytes) || bytes < 0) return null
  return { file, bytes, body: nl === -1 ? '' : text.slice(nl + 1) }
}
