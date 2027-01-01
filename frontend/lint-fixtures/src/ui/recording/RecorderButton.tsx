// The views over the recorder: no request, no socket, no store of their own.
export const ok = (id: string) => document.getElementById(id)

export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const sock = (url: string) => new WebSocket(url) // expect: no-restricted-globals

export const stored = (key: string) => sessionStorage.getItem(key) // expect: no-restricted-globals

export const viaApi = () => import('../../api/client') // expect: no-restricted-imports
