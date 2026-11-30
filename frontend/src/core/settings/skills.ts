import type { Skill } from '../api/skills'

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
