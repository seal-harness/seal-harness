import { request } from './client'
import type { Ports } from '../ports'

// core/api may call ports.http and request, but still not the browser.
export const get = (ports: Ports) => request(ports, { method: 'GET', path: '/api/x' }, (v) => v)
export const raw = (ports: Ports) => ports.http({ method: 'GET', path: '/api/x' })
export const direct = () => fetch('/api/x') // expect: no-restricted-globals
export const socket = (ports: Ports) => ports.openSocket('ws://x') // expect: no-restricted-properties
