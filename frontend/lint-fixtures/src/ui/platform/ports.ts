// The one place that creates the real ports.
export const http = (path: string) => fetch(path)
export const socket = (url: string) => new WebSocket(url)
export const timer = (fn: () => void) => setTimeout(fn, 10)
export const poll = (fn: () => void) => setInterval(fn, 10) // expect: no-restricted-globals
export const write = (el: Element, html: string) => { el.innerHTML = html } // expect: no-restricted-properties
