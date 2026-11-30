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

const path = (id: string) => `/api/skills/${encodeURIComponent(id)}`

/** Replace a skill's description and instructions. Its id and group stay as they are. */
export const updateSkill = (ports: Ports, id: string, fields: { description: string; body: string }): Promise<Result<Skill>> =>
  request(ports, { method: 'PUT', path: path(id), body: { description: fields.description, body: fields.body } }, skill)

/** Create a skill without a group. The gateway replaces a skill with the same id, so callers check first. */
export const createSkill = (ports: Ports, fields: { id: string; description: string; body: string }): Promise<Result<Skill>> =>
  request(ports, { method: 'POST', path: '/api/skills', body: { id: fields.id, description: fields.description, body: fields.body } }, skill)

export const deleteSkill = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)
