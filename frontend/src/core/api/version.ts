import { obj, str } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

export type BuildInfo = { version: string; commit: string; system: string }

/** This build's version, commit and system, for a report. */
export const getVersion = (ports: Ports): Promise<Result<BuildInfo>> =>
  request(ports, { method: 'GET', path: '/api/version' }, obj({ version: str, commit: str, system: str }))
