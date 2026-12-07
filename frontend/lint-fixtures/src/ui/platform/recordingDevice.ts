// The one file inside the permissive ui/platform tree that must not fetch: it
// owns the captured stream, so a request made here would be the recording
// leaving the browser.
export const ok = () => navigator.mediaDevices.getDisplayMedia({ video: true })

export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const xhr = (url: string) => new XMLHttpRequest().open('GET', url) // expect: no-restricted-globals

export const sock = (url: string) => new WebSocket(url) // expect: no-restricted-globals

export const beacon = (url: string, data: string) => navigator.sendBeacon(url, data) // expect: no-restricted-properties

export const stored = (key: string) => localStorage.getItem(key) // expect: no-restricted-globals
