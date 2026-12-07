import type { Ports } from '../ports'

// The recorder's core may reach neither a request, an upload nor a store: that is
// how "nothing is uploaded" is enforced rather than promised.
export const ok = (ports: Ports) => ports.clock.now()

export const upload = (ports: Ports, bytes: Blob) =>
  ports.upload({ path: '/api/x', bytes, contentType: 'video/webm' }) // expect: no-restricted-properties

export const request = (ports: Ports) =>
  ports.http({ method: 'GET', path: '/api/x' }) // expect: no-restricted-properties

export const sock = (ports: Ports) => ports.openSocket('ws://x') // expect: no-restricted-properties

export const stored = (key: string) => localStorage.getItem(key) // expect: no-restricted-globals

export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const viaApi = () => import('../api/client') // expect: no-restricted-imports
