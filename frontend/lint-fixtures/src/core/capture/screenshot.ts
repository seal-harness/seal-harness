import type { Ports } from '../ports'

// A screenshot's core may reach neither a request, an upload nor a store.
export const ok = (ports: Ports) => ports.clock.now()

export const upload = (ports: Ports, bytes: Blob) =>
  ports.upload({ path: '/api/x', bytes, contentType: 'image/png' }) // expect: no-restricted-properties

export const request = (ports: Ports) =>
  ports.http({ method: 'GET', path: '/api/x' }) // expect: no-restricted-properties

export const sock = (ports: Ports) => ports.openSocket('ws://x') // expect: no-restricted-properties

export const viaApi = () => import('../api/client') // expect: no-restricted-imports

export const logged = (x: string) => console.log(x) // expect: no-restricted-globals
