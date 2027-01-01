// The three platform files that hold a capture or read the page for a report: no
// request, no store — the same rule the recording device carries.
export const ok = () => navigator.mediaDevices.getDisplayMedia({ video: true })

export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const beacon = (url: string, data: string) => navigator.sendBeacon(url, data) // expect: no-restricted-properties

export const stored = (key: string) => localStorage.getItem(key) // expect: no-restricted-globals

export const viaApi = () => import('../../api/version') // expect: no-restricted-imports

export const logged = (x: string) => console.log(x) // expect: no-restricted-globals
