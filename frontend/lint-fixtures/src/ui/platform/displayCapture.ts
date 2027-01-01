// displayCapture owns the gate and the refusal mapping: it never makes a request
// and never keeps a store, and a refusal's browser text is never logged.
export const ok = () => window.isSecureContext

export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const logged = (x: string) => console.log(x) // expect: no-restricted-globals

export const stored = (key: string) => sessionStorage.getItem(key) // expect: no-restricted-globals

export const viaApi = () => import('../../api/version') // expect: no-restricted-imports
