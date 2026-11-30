import { arr, nullable, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/** One skill. `id` is the full id, which may start with its group, e.g. `release/changelog`. */
export type Skill = { id: string; description: string; group: string | null; body: string; updatedAt: string | null }

const raw = obj({ id: str, description: str, group: nullable(str), body: str, updated_at: nullable(str) })

export const skill: Decoder<Skill> = (v, at) => {
  const s = raw(v, at)
  return { id: s.id, description: s.description, group: s.group, body: s.body, updatedAt: s.updated_at }
}

export const listSkills = (ports: Ports): Promise<Result<Skill[]>> =>
  request(ports, { method: 'GET', path: '/api/skills' }, arr(skill))
