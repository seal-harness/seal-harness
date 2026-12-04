import { listAgents, type Agent } from '../api/agents'
import { listProviders, type Provider } from '../api/providers'
import { isStaleVersion, type Result } from '../api/client'
import { createSchedule, deleteSchedule, listSchedules, schedule as scheduleDecoder, updateSchedule, type NewSchedule, type Schedule, type ScheduleChange } from '../api/schedules'
import { bool, obj, str } from '../decode'
import type { Ports } from '../ports'
import { createStore } from '../store'
import { createSettingsDrafts } from '../settings/drafts'
import { createItemList } from '../settings/list'
import { isSetUp, providerLabel } from '../settings/providers'
import { createSelection } from '../settings/selection'
import { describeSchedule, scheduleProblem } from './cron'

/**
 * How a schedule stands in the list. Failures in a row are shown even when
 * it is off: Seal switches a schedule off after repeated failures.
 */
export type ScheduleState = { kind: 'failing'; failures: number; enabled: boolean } | { kind: 'on' } | { kind: 'off' }

export function scheduleState(s: Schedule): ScheduleState {
  if (s.failuresInARow > 0) return { kind: 'failing', failures: s.failuresInARow, enabled: s.enabled }
  return s.enabled ? { kind: 'on' } : { kind: 'off' }
}

/** The schedule in plain words when it has a common shape, else as written. */
export const scheduleWords = (s: Pick<Schedule, 'schedule'>): string => describeSchedule(s.schedule) ?? s.schedule

/**
 * The parts of a schedule the form edits. An empty time zone means UTC and
 * an empty agent means Seal's default agent; once set, the gateway can't
 * clear either, so the form only offers other values. An empty provider or
 * model means the default, and either can be cleared again.
 */
export type ScheduleFields = { name: string; schedule: string; timezone: string; agentId: string; provider: string; model: string; message: string; oneShot: boolean }

const scheduleFields = obj<ScheduleFields>({ name: str, schedule: str, timezone: str, agentId: str, provider: str, model: str, message: str, oneShot: bool })

export const fieldsOf = (s: Schedule): ScheduleFields => ({
  name: s.name, schedule: s.schedule, timezone: s.timezone ?? '', agentId: s.agentId ?? '',
  provider: s.provider ?? '', model: s.model ?? '', message: s.message, oneShot: s.oneShot,
})

const KEYS = ['name', 'schedule', 'timezone', 'agentId', 'provider', 'model', 'message', 'oneShot'] as const

const same = (a: ScheduleFields, b: ScheduleFields) => KEYS.every((k) => a[k] === b[k])

/** One entry of a select: its value and the words shown. */
export type Choice = { value: string; text: string }

/** Entries of a select under one heading; a null label: no heading. */
export type ChoiceGroup = { label: string | null; choices: Choice[] }

/**
 * The agents to choose from, grouped as the gateway groups them: those
 * without a group first, then the groups by name, each by id. A stored
 * agent that no longer exists stays choosable and is marked missing once
 * the list has loaded.
 */
export function agentChoices(agents: readonly Agent[] | undefined, current: string): ChoiceGroup[] {
  const byGroup = new Map<string | null, Agent[]>()
  for (const a of [...(agents ?? [])].sort((x, y) => x.id.localeCompare(y.id))) {
    const g = a.group?.trim() || null
    byGroup.set(g, [...(byGroup.get(g) ?? []), a])
  }
  const text = (a: Agent) => `${a.displayName?.trim() || a.id}${a.isDefault ? ' (default)' : ''}`
  const groups: ChoiceGroup[] = [...byGroup.entries()]
    .sort(([a], [b]) => (a === null ? -1 : b === null ? 1 : a.localeCompare(b)))
    .map(([label, list]) => ({ label, choices: list.map((a) => ({ value: a.id, text: text(a) })) }))
  if (current && !(agents ?? []).some((a) => a.id === current)) {
    groups.unshift({ label: null, choices: [{ value: current, text: agents === undefined ? current : `${current} (missing)` }] })
  }
  return groups
}

/**
 * The providers a schedule can be pinned to: those set up. A stored one that
 * is no longer set up stays choosable and is marked missing once loaded.
 */
export function providerChoices(providers: readonly Provider[] | undefined, current: string): Choice[] {
  const out = (providers ?? []).filter(isSetUp).map((p) => ({ value: p.name, text: providerLabel(p) }))
  if (current && !out.some((c) => c.value === current)) {
    out.unshift({ value: current, text: providers === undefined ? current : `${current} (missing)` })
  }
  return out
}

/** Model names to suggest for a provider: its default, its frequent models, then what it last listed. */
export function modelChoices(providers: readonly Provider[] | undefined, provider: string): string[] {
  const p = (providers ?? []).find((x) => x.name === provider)
  if (!p) return []
  return [...new Set([...(p.defaultModel ? [p.defaultModel] : []), ...p.models, ...p.listedModels])]
}

/** Characters as the gateway counts them. */
const length = (s: string) => [...s].length

/** What is wrong with each field, shown beside it. An empty object: nothing. */
export type FieldProblems = Partial<Record<'name' | 'schedule' | 'message', string>>

export function fieldProblems(f: ScheduleFields): FieldProblems {
  const out: FieldProblems = {}
  if (!f.name.trim()) out.name = 'Add a name.'
  else if (length(f.name) > 100) out.name = `Up to 100 characters. This has ${length(f.name)}.`
  const sched = scheduleProblem(f.schedule)
  if (sched) out.schedule = sched
  if (!f.message.trim()) out.message = 'Add a message.'
  else if (length(f.message) > 4000) out.message = `Up to 4,000 characters. This has ${length(f.message).toLocaleString('en')}.`
  else if (f.message.trimStart().startsWith('/')) out.message = "A message can't start with /. Seal would run it as a command instead of sending it to the agent."
  return out
}

const newScheduleFields = obj<NewSchedule>({ name: str, schedule: str, timezone: str, agentId: str, provider: str, model: str, message: str, enabled: bool, oneShot: bool })

const EMPTY_NEW: NewSchedule = { name: '', schedule: '', timezone: '', agentId: '', provider: '', model: '', message: '', enabled: false, oneShot: false }

/** Only the parts that differ from the saved schedule. */
function changeFrom(saved: ScheduleFields, f: ScheduleFields): ScheduleChange {
  const c: ScheduleChange = {}
  if (f.name !== saved.name) c.name = f.name.trim()
  if (f.schedule !== saved.schedule) c.schedule = f.schedule.trim()
  if (f.timezone && f.timezone !== saved.timezone) c.timezone = f.timezone
  if (f.agentId && f.agentId !== saved.agentId) c.agentId = f.agentId
  if (f.provider !== saved.provider) c.provider = f.provider
  if (f.model !== saved.model) c.model = f.model.trim()
  if (f.message !== saved.message) c.message = f.message
  if (f.oneShot !== saved.oneShot) c.oneShot = f.oneShot
  return c
}

/** The Schedules page: the list, the chosen schedule and unsaved edits. Opening it only reads. */
export function createSchedulesPage(ports: Ports) {
  const list = createItemList(() => listSchedules(ports), (s: Schedule) => s.id)
  const agents = createItemList(() => listAgents(ports), (a: Agent) => a.id)
  const providers = createItemList(() => listProviders(ports), (p: Provider) => p.name)
  const selection = createSelection(ports.tabStore, 'schedules')
  const drafts = createSettingsDrafts(ports.tabStore, 'schedules', scheduleFields)
  const newDrafts = createSettingsDrafts(ports.tabStore, 'schedules-new', newScheduleFields)
  const newForm = () => newDrafts.get().items.form ?? EMPTY_NEW
  const find = (id: string) => (list.get().data ?? []).find((s) => s.id === id)
  // Schedules whose last save Seal refused because they changed since the draft started.
  const refused = createStore<Readonly<Record<string, true>>>({})
  const settle = (id: string) => {
    if (!refused.get()[id]) return
    const { [id]: _, ...rest } = refused.get()
    refused.set(rest)
  }
  return {
    list,
    agents,
    providers,
    selection,
    drafts,
    refused,
    /** Whether Seal refused the draft's save because the schedule changed since the draft started. */
    conflicted: (id: string): boolean => drafts.get().items[id] !== undefined && refused.get()[id] === true,
    /** Go on with the draft over the schedule as stored now; saving then replaces it. */
    keepMine(s: Schedule) {
      drafts.rebase(s.id, fieldsOf(s), s.version)
      settle(s.id)
    },
    newDrafts,
    newForm,
    /** Keep what is typed into the new-schedule form in this tab. */
    editNew(f: NewSchedule) {
      const typed = f.name || f.schedule || f.timezone || f.agentId || f.provider || f.model || f.message || f.enabled || f.oneShot
      newDrafts.set('form', typed ? f : null)
    },
    /** Leave the new-schedule form; what was typed in it is dropped. */
    cancelNew() {
      newDrafts.set('form', null)
      selection.choose({ kind: 'none' })
    },
    /**
     * Create the schedule in the form, then open it. Nothing is sent while a
     * field has a problem. With no answer the list reloads and the form stays.
     */
    async create(): Promise<Result<Schedule>> {
      const f = newForm()
      const problem = Object.values(fieldProblems(f))[0]
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      const r = await createSchedule(ports, { ...f, name: f.name.trim(), schedule: f.schedule.trim(), model: f.model.trim() })
      if (r.ok) {
        list.put(r.value)
        newDrafts.set('form', null)
        selection.choose({ kind: 'item', id: r.value.id })
      } else if (r.error.kind === 'unknown') {
        void list.reload()
      }
      return r
    },
    /**
     * Delete one schedule, then load the list again so it shows what Seal
     * really has. A refused or failed delete changes nothing here.
     */
    async remove(id: string): Promise<Result<null>> {
      const r = await deleteSchedule(ports, id)
      if (!r.ok && r.error.kind !== 'unknown') return r
      await list.reload()
      if ((list.get().data ?? []).some((s) => s.id === id)) {
        return r.ok ? { ok: false, error: { kind: 'failed', message: 'Seal still lists this schedule.' } } : r
      }
      drafts.set(id, null)
      selection.choose({ kind: 'none' })
      return { ok: true, value: null }
    },
    /** Keep edited fields as a draft; edits that match the saved schedule are no draft. */
    edit(s: Schedule, f: ScheduleFields) {
      drafts.set(s.id, same(f, fieldsOf(s)) ? null : f, fieldsOf(s), s.version)
    },
    /** Drop the draft: the schedule shows as stored. */
    revert(id: string) {
      drafts.set(id, null)
      settle(id)
    },
    /**
     * Switch the saved schedule on or off at once. Only that is sent;
     * unsaved edits in the form stay a draft.
     */
    async setEnabled(id: string, enabled: boolean): Promise<Result<Schedule>> {
      const before = find(id)?.version
      const r = await updateSchedule(ports, id, { enabled })
      if (r.ok) {
        list.put(r.value)
        // This tab's own switch doesn't make its draft stale.
        if (before && drafts.get().versions[id] === before) drafts.rebase(id, fieldsOf(r.value), r.value.version)
      } else if (r.error.kind === 'unknown') void list.reload()
      return r
    },
    /**
     * Send what changed in the draft of one schedule. Nothing is sent while
     * a field has a problem. On success the list shows the schedule as the
     * gateway stored it, and the draft goes unless it changed while saving.
     * Otherwise the draft stays; with no answer the list reloads. The
     * version the draft started from goes along; when Seal refuses it as
     * stale, the list shows the schedule as stored and a choice is needed.
     */
    async save(id: string): Promise<Result<Schedule>> {
      const sent = drafts.get().items[id]
      const saved = find(id)
      if (!sent || !saved) return { ok: false, error: { kind: 'refused', message: 'There is nothing to save.' } }
      const problem = Object.values(fieldProblems(sent))[0]
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      if (refused.get()[id]) return { ok: false, error: { kind: 'refused', message: 'This schedule was changed elsewhere. Choose a version before saving.' } }
      const r = await updateSchedule(ports, id, changeFrom(fieldsOf(saved), sent), drafts.get().versions[id])
      if (r.ok) {
        list.put(r.value)
        const now = drafts.get().items[id]
        if (now && same(now, sent)) drafts.set(id, null)
        else if (now) drafts.rebase(id, fieldsOf(r.value), r.value.version)
      } else if (isStaleVersion(r.error)) {
        refused.set({ ...refused.get(), [id]: true })
        try { list.put(scheduleDecoder(r.error.details)) } catch { void list.reload() }
      } else if (r.error.kind === 'unknown') {
        void list.reload()
      }
      return r
    },
  }
}

export type SchedulesPage = ReturnType<typeof createSchedulesPage>
