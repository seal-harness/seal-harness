import { listAgents, type Agent } from '../api/agents'
import type { Result } from '../api/client'
import { createSchedule, deleteSchedule, listSchedules, updateSchedule, type NewSchedule, type Schedule, type ScheduleChange } from '../api/schedules'
import { bool, obj, str } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts } from '../settings/drafts'
import { createItemList } from '../settings/list'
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
 * clear either, so the form only offers other values.
 */
export type ScheduleFields = { name: string; schedule: string; timezone: string; agentId: string; message: string }

const scheduleFields = obj<ScheduleFields>({ name: str, schedule: str, timezone: str, agentId: str, message: str })

export const fieldsOf = (s: Schedule): ScheduleFields => ({
  name: s.name, schedule: s.schedule, timezone: s.timezone ?? '', agentId: s.agentId ?? '', message: s.message,
})

const KEYS = ['name', 'schedule', 'timezone', 'agentId', 'message'] as const

const same = (a: ScheduleFields, b: ScheduleFields) => KEYS.every((k) => a[k] === b[k])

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

const newScheduleFields = obj<NewSchedule>({ name: str, schedule: str, timezone: str, agentId: str, message: str, enabled: bool })

const EMPTY_NEW: NewSchedule = { name: '', schedule: '', timezone: '', agentId: '', message: '', enabled: false }

/** Only the parts that differ from the saved schedule. */
function changeFrom(saved: ScheduleFields, f: ScheduleFields): ScheduleChange {
  const c: ScheduleChange = {}
  if (f.name !== saved.name) c.name = f.name.trim()
  if (f.schedule !== saved.schedule) c.schedule = f.schedule.trim()
  if (f.timezone && f.timezone !== saved.timezone) c.timezone = f.timezone
  if (f.agentId && f.agentId !== saved.agentId) c.agentId = f.agentId
  if (f.message !== saved.message) c.message = f.message
  return c
}

/** The Schedules page: the list, the chosen schedule and unsaved edits. Opening it only reads. */
export function createSchedulesPage(ports: Ports) {
  const list = createItemList(() => listSchedules(ports), (s: Schedule) => s.id)
  const agents = createItemList(() => listAgents(ports), (a: Agent) => a.id)
  const selection = createSelection(ports.tabStore, 'schedules')
  const drafts = createSettingsDrafts(ports.tabStore, 'schedules', scheduleFields)
  const newDrafts = createSettingsDrafts(ports.tabStore, 'schedules-new', newScheduleFields)
  const newForm = () => newDrafts.get().items.form ?? EMPTY_NEW
  const find = (id: string) => (list.get().data ?? []).find((s) => s.id === id)
  return {
    list,
    agents,
    selection,
    drafts,
    newDrafts,
    newForm,
    /** Keep what is typed into the new-schedule form in this tab. */
    editNew(f: NewSchedule) {
      const typed = f.name || f.schedule || f.timezone || f.agentId || f.message || f.enabled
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
      const r = await createSchedule(ports, { ...f, name: f.name.trim(), schedule: f.schedule.trim() })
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
      drafts.set(s.id, same(f, fieldsOf(s)) ? null : f)
    },
    revert: (id: string) => drafts.set(id, null),
    /**
     * Switch the saved schedule on or off at once. Only that is sent;
     * unsaved edits in the form stay a draft.
     */
    async setEnabled(id: string, enabled: boolean): Promise<Result<Schedule>> {
      const r = await updateSchedule(ports, id, { enabled })
      if (r.ok) list.put(r.value)
      else if (r.error.kind === 'unknown') void list.reload()
      return r
    },
    /**
     * Send what changed in the draft of one schedule. Nothing is sent while
     * a field has a problem. On success the list shows the schedule as the
     * gateway stored it, and the draft goes unless it changed while saving.
     * Otherwise the draft stays; with no answer the list reloads.
     */
    async save(id: string): Promise<Result<Schedule>> {
      const sent = drafts.get().items[id]
      const saved = find(id)
      if (!sent || !saved) return { ok: false, error: { kind: 'refused', message: 'There is nothing to save.' } }
      const problem = Object.values(fieldProblems(sent))[0]
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      const r = await updateSchedule(ports, id, changeFrom(fieldsOf(saved), sent))
      if (r.ok) {
        list.put(r.value)
        const now = drafts.get().items[id]
        if (now && same(now, sent)) drafts.set(id, null)
      } else if (r.error.kind === 'unknown') {
        void list.reload()
      }
      return r
    },
  }
}

export type SchedulesPage = ReturnType<typeof createSchedulesPage>
