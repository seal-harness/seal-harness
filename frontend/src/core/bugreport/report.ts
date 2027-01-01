import type { BuildInfo } from '../api/version'
import { utc, versionText, type Report } from '../setup/report'
import { artifactText, windowText, type Artifact, type CaptureFacts } from './facts'

export type { BuildInfo }

/** A report for the maintainers, plus the two sentences that belong to one place each. */
export type BugReport = Report & {
  /** The line that goes into the copied text, for a maintainer. `null` when nothing was captured. */
  attached: string | null
  /** The sentence the dialog shows beside Save. Never part of the copied text. */
  dialogNote: string | null
}

const DIALOG_NOTE = 'Save downloads this as a file; attach it to the issue.'
const LEFT_OUT = 'Left out: the host, cookies, the transcript, the console log.'

/**
 * The pathname of `page`, whatever it was handed: a full URL loses its host, its
 * query and its fragment, so a caller cannot leak either by passing one.
 */
export function pathnameOf(page: string): string {
  const noFragment = page.split('#')[0] ?? ''
  const noQuery = noFragment.split('?')[0] ?? ''
  const scheme = /^[a-z][a-z0-9+.-]*:\/\/[^/]*/i.exec(noQuery)
  const path = scheme ? noQuery.slice(scheme[0].length) : noQuery
  return path.startsWith('/') ? path : `/${path}`
}

/** Whether a capture produced anything: no bytes, or an image with no pixels, is nothing. */
export function hasContent(artifact: Artifact | null): artifact is Artifact {
  if (artifact === null) return false
  if (artifact.bytes.size === 0) return false
  return artifact.kind !== 'image' || (artifact.width > 0 && artifact.height > 0)
}

export function bugReport(
  facts: CaptureFacts, artifact: Artifact | null, build: BuildInfo | null, whatWentWrong: string,
): BugReport {
  const captured = hasContent(artifact) ? artifact : null
  const fields: [string, string | null][] = [
    ['Seal version', versionText(build)],
    ['Page', pathnameOf(facts.page)],
    ['Captured', utc(new Date(facts.at).toISOString())],
    ['Browser', facts.browser],
    ['Window', windowText(facts.window)],
    ['Capture', captured === null ? null : artifactText(captured)],
  ]
  const rows = fields.filter((r): r is [string, string] => r[1] !== null)
  const attached = captured === null
    ? null
    : captured.kind === 'image'
      ? 'A screenshot is attached; the file is in Downloads.'
      : 'A recording is attached; the file is in Downloads.'
  const note = whatWentWrong.trim()
  const parts = [rows.map(([k, v]) => `${k}: ${v}`).join('\n')]
  if (note !== '') parts.push(note)
  if (attached !== null) parts.push(attached)
  return {
    rows,
    text: parts.join('\n'),
    leftOut: LEFT_OUT,
    attached,
    dialogNote: attached === null ? null : DIALOG_NOTE,
  }
}
