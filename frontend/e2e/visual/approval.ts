/**
 * The visual gate. approved.json holds, per scene, the SHA-256 of the
 * screenshot a person looked at and accepted, with their name, the date and
 * why. A scene with an approval fails as soon as its screenshot changes at
 * all; a scene without one only reports, until someone approves it.
 *
 * Approve with `npm run visual:approve -- <scene> --by "<name>" --why "<reason>"`
 * (see approve.ts), after looking at the scene in the visual report.
 */
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
export const APPROVED_FILE = join(here, 'approved.json')

export type Approval = {
  /** SHA-256 of the approved actual.png, as `sha256sum` prints it. */
  sha256: string
  /** Who looked at the screenshot and accepted it. */
  by: string
  /** The day it was approved, YYYY-MM-DD. */
  date: string
  /** Why the screenshot is right, in a few words. */
  why: string
}

export type Approvals = Record<string, Approval>

/**
 * Until a scene is approved, a difference from the reference is reported,
 * not failed: the new app differs from the design on purpose in many places,
 * and the owner decides scene by scene. Dark scenes compare against
 * references derived from the light ones, so they are never gated by the
 * reference, only by an approval. Set this to false once every light scene
 * is approved, and an unapproved light scene must then equal its reference.
 */
export const UNAPPROVED_REPORT_ONLY = true

export type Verdict =
  /** The screenshot is the approved one, or equals the reference. */
  | { status: 'pass'; reason: string }
  /** Differs, but nothing approves or forbids it yet: listed only. */
  | { status: 'report'; reason: string }
  | { status: 'fail'; reason: string }

export const sha256 = (data: Buffer): string => createHash('sha256').update(data).digest('hex')

/** What is wrong with one approved.json entry; empty when nothing is. */
export function problemsOf(entry: unknown): string[] {
  if (typeof entry !== 'object' || entry === null) return ['is not an object']
  const e = entry as Record<string, unknown>
  const text = (k: string) => (typeof e[k] === 'string' ? (e[k] as string).trim() : '')
  const problems: string[] = []
  if (!text('by')) problems.push('names no approver ("by")')
  if (!/^[0-9a-f]{64}$/.test(text('sha256'))) problems.push('has no SHA-256 ("sha256", 64 lowercase hex digits)')
  if (!/^\d{4}-\d{2}-\d{2}$/.test(text('date'))) problems.push('has no date ("date", YYYY-MM-DD)')
  if (!text('why')) problems.push('gives no reason ("why")')
  return problems
}

/** Whether a scene's screenshot passes, fails or is only reported. */
export function judge(
  scene: string,
  actualSha256: string,
  differing: number,
  approvals: Readonly<Record<string, unknown>>,
): Verdict {
  if (Object.prototype.hasOwnProperty.call(approvals, scene)) {
    const entry = approvals[scene]
    const problems = problemsOf(entry)
    if (problems.length) return { status: 'fail', reason: `its entry in approved.json ${problems.join(', ')}` }
    const a = entry as Approval
    if (a.sha256 === actualSha256) return { status: 'pass', reason: `approved by ${a.by} on ${a.date}` }
    return {
      status: 'fail',
      reason: `the screenshot changed since ${a.by} approved it on ${a.date} (approved ${a.sha256.slice(0, 12)}, now ${actualSha256.slice(0, 12)})`,
    }
  }
  if (differing === 0) return { status: 'pass', reason: 'equals the reference' }
  if (scene.endsWith('.dark')) return { status: 'report', reason: 'dark scene, not approved yet' }
  if (UNAPPROVED_REPORT_ONLY) return { status: 'report', reason: 'not approved yet' }
  return { status: 'fail', reason: `${differing} pixels differ from the reference and no one approved the difference` }
}

export function readApprovals(): Record<string, unknown> {
  const parsed: unknown = JSON.parse(readFileSync(APPROVED_FILE, 'utf8'))
  if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
    throw new Error('approved.json must hold one object, keyed by scene name')
  }
  return parsed as Record<string, unknown>
}
