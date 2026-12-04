import { isStaleVersion, type Result } from '../api/client'
import { createSkill, deleteSkill, listSkills, skill as skillDecoder, updateSkill, type Skill } from '../api/skills'
import { obj, str } from '../decode'
import type { Ports } from '../ports'
import { createStore } from '../store'
import { createSettingsDrafts, driftOf, type Drift } from './drafts'
import { groupProblem } from './groups'
import { createItemList } from './list'
import { createSelection } from './selection'

export type SkillGroup = { label: string | null; skills: Skill[] }

const groupOf = (s: Skill): string | null => s.group?.trim() || null

/** Skills by group: those without a group first, then the groups by name, each in list order. */
export function groupSkills(skills: readonly Skill[]): SkillGroup[] {
  const byGroup = new Map<string | null, Skill[]>()
  for (const s of skills) {
    const g = groupOf(s)
    byGroup.set(g, [...(byGroup.get(g) ?? []), s])
  }
  return [...byGroup.entries()]
    .sort(([a], [b]) => (a === null ? -1 : b === null ? 1 : a.localeCompare(b)))
    .map(([label, list]) => ({ label, skills: list }))
}

/**
 * The name to show: the id without the gateway's `user/` and the group in
 * front. The full id is what every request uses.
 */
export function shortName(s: Skill): string {
  const g = groupOf(s)
  const id = s.id.startsWith('user/') ? s.id.slice(5) : s.id
  return g && id.startsWith(`${g}/`) ? id.slice(g.length + 1) : id
}

/** The parts of a skill this page edits. Its name and group stay as they are. */
export type SkillFields = { description: string; body: string }

const skillFields = obj<SkillFields>({ description: str, body: str })

export const fieldsOf = (s: Skill): SkillFields => ({ description: s.description, body: s.body })

const same = (a: SkillFields, b: SkillFields) => a.description === b.description && a.body === b.body

/** The form for a new skill. An empty group means none. */
export type NewSkillFields = { name: string; group: string; description: string; body: string }

// A form kept by an older page has no group.
const newSkillFields = obj<NewSkillFields>({ name: str, group: (v) => (typeof v === 'string' ? v : ''), description: str, body: str })

const EMPTY_NEW: NewSkillFields = { name: '', group: '', description: '', body: '' }

const NAME = /^[A-Za-z0-9_-]+$/

const lastPart = (id: string) => id.slice(id.lastIndexOf('/') + 1)

/**
 * Why a new skill can't be created yet, or null. A name already used in
 * the same group (or by a skill without a group, when none is given) is
 * refused: the gateway would replace that skill.
 */
export function newSkillProblem(f: NewSkillFields, skills: readonly Skill[]): string | null {
  const name = f.name.trim()
  const group = f.group.trim()
  if (!name || !f.description.trim() || !f.body.trim()) return 'Add a name, description and instructions.'
  if (!NAME.test(name)) return 'A name uses only letters, digits, dashes and underscores.'
  const groupWrong = groupProblem(group)
  if (groupWrong) return groupWrong
  if (skills.some((s) => s.id === (group ? `user/${group}/${name}` : `user/${name}`))) {
    return `Another skill ${group ? `in ${group} ` : ''}is already called ${name}. Pick a different name.`
  }
  return null
}


/**
 * Why a stored skill can't be saved, or null: its group is from before
 * groups had to be plain names, and Seal refuses to write it there. The
 * group can't be changed here, so the way out is a new skill.
 */
export function skillGroupProblem(skill: Skill): string | null {
  const g = skill.group?.trim() ?? ''
  return groupProblem(g) === null ? null
    : `The group "${g}" is from before groups had to be plain names, so Seal can't save changes to this skill. Create it again in a group of letters, digits, dashes and underscores, then delete this one.`
}

/** The Skills page: the list, the chosen skill and unsaved edits. Opening it only reads. */
export function createSkillsPage(ports: Ports) {
  const list = createItemList(() => listSkills(ports), (s: Skill) => s.id)
  const selection = createSelection(ports.tabStore, 'skills')
  const drafts = createSettingsDrafts(ports.tabStore, 'skills', skillFields)
  const newDrafts = createSettingsDrafts(ports.tabStore, 'skills-new', newSkillFields)
  const newForm = () => newDrafts.get().items.form ?? EMPTY_NEW
  // Skills whose last save Seal refused because they changed since the draft started.
  const refused = createStore<Readonly<Record<string, true>>>({})
  const settle = (id: string) => {
    if (!refused.get()[id]) return
    const { [id]: _, ...rest } = refused.get()
    refused.set(rest)
  }
  return {
    list,
    selection,
    drafts,
    refused,
    /** Keep edited fields as a draft; edits that match the saved skill are no draft. */
    edit(skill: Skill, fields: SkillFields) {
      drafts.set(skill.id, same(fields, fieldsOf(skill)) ? null : fields, fieldsOf(skill), skill.version)
    },
    /** Drop the draft: the skill shows as stored. */
    revert(id: string) {
      drafts.set(id, null)
      settle(id)
    },
    /**
     * Whether `skill`, as now stored, changed elsewhere since its draft
     * started: seen in the list, or Seal refused the save for it.
     */
    drift(skill: Skill): Drift {
      const { items, bases } = drafts.get()
      if (items[skill.id] && refused.get()[skill.id]) return 'changed'
      return driftOf(items[skill.id], bases[skill.id], fieldsOf(skill), same)
    },
    /** Go on with the draft over the newer stored version; saving then replaces that version. */
    keepMine(skill: Skill) {
      drafts.rebase(skill.id, fieldsOf(skill), skill.version)
      settle(skill.id)
    },
    /**
     * Send the draft of one skill. On success the list shows the skill as
     * the gateway read it back, and the draft goes unless it changed while
     * saving. Otherwise the draft stays; with no answer the list reloads.
     * A draft whose skill changed elsewhere is not sent until a version is chosen.
     * The version the draft started from goes along, so Seal refuses the
     * save if the skill changed since; the list then shows it as stored.
     */
    newDrafts,
    newForm,
    editNew(f: NewSkillFields) {
      newDrafts.set('form', f.name || f.group || f.description || f.body ? f : null)
    },
    /** Leave the new-skill form; what was typed in it is dropped. */
    cancelNew() {
      newDrafts.set('form', null)
      selection.choose({ kind: 'none' })
    },
    /** Create the skill in the form, then open it. Nothing is sent while the form has a problem. */
    async create(): Promise<Result<unknown>> {
      const f = newForm()
      const problem = newSkillProblem(f, list.get().data ?? [])
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      const name = f.name.trim()
      const group = f.group.trim() || null
      const r = await createSkill(ports, { id: name, ...(group ? { group } : {}), description: f.description, body: f.body })
      if (r.ok || r.error.kind === 'unknown') {
        await list.reload()
        const made = (list.get().data ?? []).find((s) => (s.group?.trim() || null) === group && lastPart(s.id) === name)
        if (made) {
          newDrafts.set('form', null)
          selection.choose({ kind: 'item', id: made.id })
          return { ok: true, value: made }
        }
      }
      return r
    },
    /**
     * Delete one skill by its full id, then load the list again: it shows
     * what Seal really has. A skill still listed afterwards is reported.
     */
    async remove(id: string): Promise<Result<unknown>> {
      const r = await deleteSkill(ports, id)
      if (!r.ok && r.error.kind !== 'unknown') return r
      await list.reload()
      if ((list.get().data ?? []).some((s) => s.id === id)) {
        return r.ok
          ? { ok: false, error: { kind: 'failed', message: 'Seal still lists this skill. Skills built into Seal come back after a delete.' } }
          : r
      }
      drafts.set(id, null)
      selection.choose({ kind: 'none' })
      return { ok: true, value: null }
    },
    async save(id: string): Promise<Result<Skill>> {
      const sent = drafts.get().items[id]
      if (!sent) return { ok: false, error: { kind: 'refused', message: 'There is nothing to save.' } }
      const stored = (list.get().data ?? []).find((s) => s.id === id)
      const groupWrong = stored ? skillGroupProblem(stored) : null
      if (groupWrong) return { ok: false, error: { kind: 'refused', message: groupWrong } }
      if (stored && driftOf(sent, drafts.get().bases[id], fieldsOf(stored), same) === 'changed') {
        return { ok: false, error: { kind: 'refused', message: 'This skill was changed elsewhere. Choose a version before saving.' } }
      }
      const r = await updateSkill(ports, id, sent, drafts.get().versions[id])
      if (r.ok) {
        list.put(r.value)
        const now = drafts.get().items[id]
        if (now && same(now, sent)) drafts.set(id, null)
        // Typed on while saving: the draft now starts from what was saved.
        else if (now) drafts.rebase(id, fieldsOf(r.value), r.value.version)
      } else if (isStaleVersion(r.error)) {
        refused.set({ ...refused.get(), [id]: true })
        try { list.put(skillDecoder(r.error.details)) } catch { void list.reload() }
      } else if (r.error.kind === 'unknown') {
        void list.reload()
      }
      return r
    },
  }
}

export type SkillsPage = ReturnType<typeof createSkillsPage>
