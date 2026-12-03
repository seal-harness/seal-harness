import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/**
 * One schedule: a message sent to an agent whenever its five-part schedule
 * text matches. Times are the gateway's ISO strings. `nextRun` is only
 * known when the schedule was read on its own (`getSchedule`). `version`
 * is Seal's version of its edited parts and on/off state, when Seal sends
 * one; a recorded run leaves it as it is.
 */
export type Schedule = {
  id: string
  name: string
  schedule: string
  /** Null: the gateway uses UTC. */
  timezone: string | null
  message: string
  /** Null: Seal's default agent. */
  agentId: string | null
  /** Null: the agent's or Seal's default provider. */
  provider: string | null
  /** Null: the default model. */
  model: string | null
  enabled: boolean
  /** Switched off after its first run. */
  oneShot: boolean
  lastRun: string | null
  runs: number
  failuresInARow: number
  nextRun?: string | null
  version?: string
}

const raw = obj({
  id: str,
  name: str,
  schedule: str,
  timezone: nullable(str),
  prompt: str,
  agent_def_id: nullable(str),
  provider: nullable(str),
  model: nullable(str),
  enabled: bool,
  one_shot: nullable(bool),
  last_fire: nullable(str),
  run_count: nullable(num),
  consecutive_failures: nullable(num),
  version: nullable(str),
})

export const schedule: Decoder<Schedule> = (v, at) => {
  const s = raw(v, at)
  const out: Schedule = {
    id: s.id,
    name: s.name,
    schedule: s.schedule,
    timezone: s.timezone,
    message: s.prompt,
    agentId: s.agent_def_id,
    provider: s.provider || null,
    model: s.model || null,
    enabled: s.enabled,
    oneShot: s.one_shot === true,
    lastRun: s.last_fire,
    runs: s.run_count ?? 0,
    failuresInARow: s.consecutive_failures ?? 0,
    ...(s.version ? { version: s.version } : {}),
  }
  if (typeof v === 'object' && v !== null && 'next_fire' in v) out.nextRun = nullable(str)((v as { next_fire: unknown }).next_fire, 'next_fire')
  return out
}

const path = (id: string) => `/api/cron/${encodeURIComponent(id)}`

export const listSchedules = (ports: Ports): Promise<Result<Schedule[]>> =>
  request(ports, { method: 'GET', path: '/api/cron' }, arr(schedule))

/** One schedule with its next run. */
export const getSchedule = (ports: Ports, id: string): Promise<Result<Schedule>> =>
  request(ports, { method: 'GET', path: path(id) }, schedule)

/**
 * The parts of a schedule that can be changed. A part left out stays as it
 * is. An empty provider or model clears it: the default is used again.
 */
export type ScheduleChange = Partial<{ name: string; schedule: string; timezone: string; agentId: string; provider: string; model: string; message: string; enabled: boolean; oneShot: boolean }>

function wireChange(c: ScheduleChange): Record<string, unknown> {
  const out: Record<string, unknown> = {}
  if (c.name !== undefined) out.name = c.name
  if (c.schedule !== undefined) out.schedule = c.schedule
  if (c.timezone !== undefined) out.timezone = c.timezone
  if (c.agentId !== undefined) out.agent_def_id = c.agentId
  if (c.provider !== undefined) out.provider = c.provider
  if (c.model !== undefined) out.model = c.model
  if (c.message !== undefined) out.prompt = c.message
  if (c.enabled !== undefined) out.enabled = c.enabled
  if (c.oneShot !== undefined) out.one_shot = c.oneShot
  return out
}

/**
 * Change some parts of a schedule; answers with the schedule as stored,
 * with its next run. With `ifVersion`, Seal refuses the change when the
 * schedule's edited parts or on/off state changed since that version was read.
 */
export const updateSchedule = (ports: Ports, id: string, change: ScheduleChange, ifVersion?: string): Promise<Result<Schedule>> =>
  request(ports, { method: 'PUT', path: path(id), body: { ...wireChange(change), ...(ifVersion ? { if_version: ifVersion } : {}) } }, schedule)

/** A new schedule. An empty time zone, agent, provider or model is left out: UTC and the defaults. */
export type NewSchedule = { name: string; schedule: string; timezone: string; agentId: string; provider: string; model: string; message: string; enabled: boolean; oneShot: boolean }

export const createSchedule = (ports: Ports, n: NewSchedule): Promise<Result<Schedule>> =>
  request(ports, {
    method: 'POST',
    path: '/api/cron',
    body: {
      name: n.name,
      schedule: n.schedule,
      prompt: n.message,
      enabled: n.enabled,
      ...(n.oneShot ? { one_shot: true } : {}),
      ...(n.provider ? { provider: n.provider } : {}),
      ...(n.model ? { model: n.model } : {}),
      ...(n.timezone ? { timezone: n.timezone } : {}),
      ...(n.agentId ? { agent_def_id: n.agentId } : {}),
    },
  }, schedule)

export const deleteSchedule = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)
