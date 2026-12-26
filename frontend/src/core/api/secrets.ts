import { arr, str } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

// The gateway never returns a secret's value; these calls send one at most
// once and keep nothing.

const path = (name: string) => `/api/secrets/${encodeURIComponent(name)}`
const nothing = () => null

export const listSecretNames = (ports: Ports): Promise<Result<string[]>> =>
  request(ports, { method: 'GET', path: '/api/secrets' }, arr(str))

/** Store a new secret. The gateway replaces one with the same name, so callers check first. */
export const addSecret = (ports: Ports, name: string, value: string): Promise<Result<null>> =>
  request(ports, { method: 'POST', path: '/api/secrets', body: { name, value } }, nothing)

export const replaceSecret = (ports: Ports, name: string, value: string): Promise<Result<null>> =>
  request(ports, { method: 'PUT', path: path(name), body: { value } }, nothing)

export const deleteSecret = (ports: Ports, name: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(name) }, nothing)
