import { getAttachmentSettings, LIMIT_KEYS, putAttachmentSettings, type AttachmentLimits, type AttachmentSettings, type LimitKey } from '../api/attachments'
import { isSettingsUnreadable, type Result } from '../api/client'
import { attachmentLimits } from '../attachments/limits'
import { nullable, obj, str } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts, driftOf, type Drift } from './drafts'
import { createItemList } from './list'

/** What each limit is called, and its unit. */
export const LIMIT_TEXT: Record<LimitKey, { label: string; noun: string; unit: 'MB' | 'files'; about: string }> = {
  maxFileMb: { label: 'Largest file', noun: 'the largest file', unit: 'MB', about: 'A larger file is refused before it is uploaded.' },
  maxFilesPerMessage: { label: 'Most files in one message', noun: 'the most files in one message', unit: 'files', about: 'More files are refused when they are added.' },
  maxUnsentMbPerSession: { label: 'Most unsent files in a session', noun: 'the most unsent files in a session', unit: 'MB', about: 'The total size of the files attached in one session that were not sent yet.' },
}

/** The form: each limit as typed, or null to go back to its default. */
export type LimitsForm = Record<LimitKey, string | null>

const limitsForm = obj<LimitsForm>({ maxFileMb: nullable(str), maxFilesPerMessage: nullable(str), maxUnsentMbPerSession: nullable(str) })

export const formOf = (l: AttachmentLimits): LimitsForm => ({
  maxFileMb: String(l.maxFileMb), maxFilesPerMessage: String(l.maxFilesPerMessage), maxUnsentMbPerSession: String(l.maxUnsentMbPerSession),
})

const same = (a: LimitsForm, b: LimitsForm) => LIMIT_KEYS.every((k) => a[k] === b[k])

const WHOLE = /^\d+$/

/** Why the form can't be saved, as a fixed sentence, or null. */
export function limitsProblem(f: LimitsForm, bounds: AttachmentSettings['bounds']): string | null {
  for (const k of LIMIT_KEYS) {
    const v = f[k]
    if (v === null) continue
    const { min, max } = bounds[k]
    const n = Number(v.trim())
    if (!WHOLE.test(v.trim()) || n < min || n > max) {
      const t = LIMIT_TEXT[k]
      const noun = t.noun.charAt(0).toUpperCase() + t.noun.slice(1)
      return `${noun} is a whole number${t.unit === 'MB' ? ' of MB' : ''} from ${min} to ${max}.`
    }
  }
  return null
}

/** The PUT body: only the limits that differ from what is stored; a reset is null. */
export function limitsBody(f: LimitsForm, stored: AttachmentLimits): Partial<Record<LimitKey, number | null>> {
  const out: Partial<Record<LimitKey, number | null>> = {}
  for (const k of LIMIT_KEYS) {
    const v = f[k]
    if (v === null) out[k] = null
    else if (Number(v.trim()) !== stored[k]) out[k] = Number(v.trim())
  }
  return out
}

const refused = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', message } })

/** The Attachments settings: the limits in effect and an unsaved edit of them, kept in this tab. */
export function createAttachmentsPage(ports: Ports) {
  const shared = attachmentLimits(ports)
  const state = createItemList<AttachmentSettings>(async () => {
    const r = await getAttachmentSettings(ports)
    if (!r.ok) return r
    shared.put(r.value)
    return { ok: true, value: [r.value] }
  }, () => 'limits')
  const drafts = createSettingsDrafts(ports.tabStore, 'attachments', limitsForm)
  const stored = () => state.get().data?.[0]
  const draft = () => drafts.get().items.form
  return {
    state,
    drafts,
    stored,
    /** The form as shown: the draft, else the stored limits; undefined until loaded. */
    form: (): LimitsForm | undefined => {
      const s = stored()
      return draft() ?? (s ? formOf(s.limits) : undefined)
    },
    edit(f: LimitsForm) {
      const s = stored()
      if (!s) return
      drafts.set('form', same(f, formOf(s.limits)) ? null : f, formOf(s.limits))
    },
    revert: () => drafts.set('form', null),
    drift(): Drift {
      const s = stored()
      return s ? driftOf(draft(), drafts.get().bases.form, formOf(s.limits), same) : 'none'
    },
    keepMine() {
      const s = stored()
      if (s) drafts.rebase('form', formOf(s.limits))
    },
    /** Send the draft. Refusals and failures are fixed sentences; the draft stays until saved. */
    async save(): Promise<Result<AttachmentSettings>> {
      const s = stored()
      const sent = draft()
      if (!s || !sent) return refused('There is nothing to save.')
      if (driftOf(sent, drafts.get().bases.form, formOf(s.limits), same) === 'changed') return refused('These limits were changed elsewhere. Choose a version before saving.')
      const problem = limitsProblem(sent, s.bounds)
      if (problem) return refused(problem)
      const r = await putAttachmentSettings(ports, limitsBody(sent, s.limits))
      if (r.ok) {
        state.put(r.value)
        shared.put(r.value)
        const now = draft()
        if (now && same(now, sent)) drafts.set('form', null)
        else if (now) drafts.rebase('form', formOf(r.value.limits))
        return r
      }
      if (r.error.kind === 'unknown') { void state.reload(); return r }
      if (isSettingsUnreadable(r.error)) return { ok: false, error: { ...r.error, message: "Seal can't read its settings file, so nothing was changed." } }
      if (r.error.kind === 'refused') return { ok: false, error: { ...r.error, message: 'Seal refused these limits. Each must be a whole number within its range.' } }
      return { ok: false, error: { ...r.error, message: "Seal couldn't save the limits." } }
    },
  }
}

export type AttachmentsPage = ReturnType<typeof createAttachmentsPage>
