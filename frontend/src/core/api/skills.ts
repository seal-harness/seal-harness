import { arr, nullable, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/**
 * One skill. `id` is the full id, which may start with its group, e.g.
 * `release/changelog`. `version` is Seal's version of it, when Seal sends one.
 */
export type Skill = { id: string; description: string; group: string | null; body: string; updatedAt: string | null; version?: string | null }

const raw = obj({ id: str, description: str, group: nullable(str), body: str, updated_at: nullable(str), version: nullable(str) })

export const skill: Decoder<Skill> = (v, at) => {
  const s = raw(v, at)
  return { id: s.id, description: s.description, group: s.group, body: s.body, updatedAt: s.updated_at, ...(s.version ? { version: s.version } : {}) }
}

export const listSkills = (ports: Ports): Promise<Result<Skill[]>> =>
  request(ports, { method: 'GET', path: '/api/skills' }, arr(skill))

const path = (id: string) => `/api/skills/${encodeURIComponent(id)}`

/**
 * Replace a skill's description and instructions. Its id and group stay as
 * they are. With `ifVersion`, Seal refuses the save when the skill was
 * changed since that version was read.
 */
export const updateSkill = (ports: Ports, id: string, fields: { description: string; body: string }, ifVersion?: string): Promise<Result<Skill>> =>
  request(ports, { method: 'PUT', path: path(id), body: { description: fields.description, body: fields.body, ...(ifVersion ? { if_version: ifVersion } : {}) } }, skill)

/** Create a skill, in a group when one is given. The gateway replaces a skill with the same id, so callers check first. */
export const createSkill = (ports: Ports, fields: { id: string; group?: string; description: string; body: string }): Promise<Result<Skill>> =>
  request(ports, {
    method: 'POST',
    path: '/api/skills',
    body: { id: fields.id, ...(fields.group ? { group: fields.group } : {}), description: fields.description, body: fields.body },
  }, skill)

export const deleteSkill = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)
