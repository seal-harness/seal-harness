import { getContextSettings, putContextSettings, type ContextSettings } from '../api/context'
import { isSettingsUnreadable, type Result } from '../api/client'
import { nullable, obj, str } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts, driftOf, type Drift } from './drafts'
import { createItemList } from './list'

/** The form: the threshold as typed, or null to go back to its default. */
export type ThresholdForm = { warnAtPercent: string | null }

const thresholdForm = obj<ThresholdForm>({ warnAtPercent: nullable(str) })

export const formOf = (s: ContextSettings): ThresholdForm => ({ warnAtPercent: String(s.warnAtPercent) })

const same = (a: ThresholdForm, b: ThresholdForm) => a.warnAtPercent === b.warnAtPercent

const WHOLE = /^\d+$/

/**
 * Why the form can't be saved, as a fixed sentence, or null.
 *
 * An empty string means "unchanged", not "zero": the field always starts from
 * the value in effect, so clearing it is not a way to reach the default — the
 * Reset button is.
 */
export function thresholdProblem(f: ThresholdForm, bounds: ContextSettings['bounds']): string | null {
  const v = f.warnAtPercent
  if (v === null) return null
  const { min, max } = bounds.warnAtPercent
  const n = Number(v.trim())
  if (v.trim() === '' || !WHOLE.test(v.trim()) || n < min || n > max) {
    return `Warn at is a whole number of percent from ${min} to ${max}.`
  }
  return null
}

const refused = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', message } })

/**
 * The Context settings page: the threshold in effect and an unsaved edit of it,
 * kept in this tab.
 *
 * There is deliberately no shared "limits source" like the attachment limits
 * have: that one exists because every message box reads it. This threshold has
 * one consumer — this page — so the extra lazy-loading state machine would have
 * no second caller.
 */
export function createContextPage(ports: Ports) {
  const state = createItemList<ContextSettings>(async () => {
    const r = await getContextSettings(ports)
    return r.ok ? { ok: true, value: [r.value] } : r
  }, () => 'threshold')
  const drafts = createSettingsDrafts(ports.tabStore, 'context', thresholdForm)
  const stored = () => state.get().data?.[0]
  const draft = () => drafts.get().items.form
  return {
    state,
    drafts,
    stored,
    /** The form as shown: the draft, else the stored threshold; undefined until loaded. */
    form: (): ThresholdForm | undefined => {
      const s = stored()
      return draft() ?? (s ? formOf(s) : undefined)
    },
    edit(f: ThresholdForm) {
      const s = stored()
      if (!s) return
      drafts.set('form', same(f, formOf(s)) ? null : f, formOf(s))
    },
    revert: () => drafts.set('form', null),
    drift(): Drift {
      const s = stored()
      return s ? driftOf(draft(), drafts.get().bases.form, formOf(s), same) : 'none'
    },
    keepMine() {
      const s = stored()
      if (s) drafts.rebase('form', formOf(s))
    },
    /** Send the draft. Refusals and failures are fixed sentences; the draft stays until saved. */
    async save(): Promise<Result<ContextSettings>> {
      const s = stored()
      const sent = draft()
      if (!s || !sent) return refused('There is nothing to save.')
      if (driftOf(sent, drafts.get().bases.form, formOf(s), same) === 'changed') {
        return refused('This threshold was changed elsewhere. Choose a version before saving.')
      }
      const problem = thresholdProblem(sent, s.bounds)
      if (problem) return refused(problem)
      const body = sent.warnAtPercent === null ? null : Number(sent.warnAtPercent.trim())
      const r = await putContextSettings(ports, { warnAtPercent: body })
      if (r.ok) {
        state.put(r.value)
        const now = draft()
        if (now && same(now, sent)) drafts.set('form', null)
        else if (now) drafts.rebase('form', formOf(r.value))
        return r
      }
      if (r.error.kind === 'unknown') { void state.reload(); return r }
      if (isSettingsUnreadable(r.error)) {
        return { ok: false, error: { ...r.error, message: "Seal can't read its settings file, so nothing was changed." } }
      }
      if (r.error.kind === 'refused') {
        return { ok: false, error: { ...r.error, message: 'Seal refused this threshold. It must be a whole number within its range.' } }
      }
      return { ok: false, error: { ...r.error, message: "Seal couldn't save the threshold." } }
    },
  }
}

export type ContextPage = ReturnType<typeof createContextPage>
