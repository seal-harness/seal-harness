import type { Ports } from '../ports'

// core/connection opens the stream socket, and makes no requests.
export const open = (ports: Ports) => ports.openSocket('ws://x')
export const get = (ports: Ports) => ports.http({ method: 'GET', path: '/api/x' }) // expect: no-restricted-properties
