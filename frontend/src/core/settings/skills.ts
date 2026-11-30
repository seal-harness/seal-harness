import type { Result } from '../api/client'
import { listSkills, updateSkill, type Skill } from '../api/skills'
import { obj, str } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts } from './drafts'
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

/** The Skills page: the list, the chosen skill and unsaved edits. Opening it only reads. */
export function createSkillsPage(ports: Ports) {
  const list = createItemList(() => listSkills(ports), (s: Skill) => s.id)
  const selection = createSelection(ports.tabStore, 'skills')
  const drafts = createSettingsDrafts(ports.tabStore, 'skills', skillFields)
  return {
    list,
    selection,
    drafts,
    /** Keep edited fields as a draft; edits that match the saved skill are no draft. */
    edit(skill: Skill, fields: SkillFields) {
      drafts.set(skill.id, same(fields, fieldsOf(skill)) ? null : fields)
    },
    revert: (id: string) => drafts.set(id, null),
    /**
     * Send the draft of one skill. On success the list shows the skill as
     * the gateway read it back, and the draft goes unless it changed while
     * saving. Otherwise the draft stays; with no answer the list reloads.
     */
    async save(id: string): Promise<Result<Skill>> {
      const sent = drafts.get().items[id]
      if (!sent) return { ok: false, error: { kind: 'refused', message: 'There is nothing to save.' } }
      const r = await updateSkill(ports, id, sent)
      if (r.ok) {
        list.put(r.value)
        const now = drafts.get().items[id]
        if (now && same(now, sent)) drafts.set(id, null)
      } else if (r.error.kind === 'unknown') {
        list.reload()
      }
      return r
    },
  }
}

export type SkillsPage = ReturnType<typeof createSkillsPage>
