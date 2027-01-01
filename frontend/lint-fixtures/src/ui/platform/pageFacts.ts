// pageFacts reads the page for a report: it never makes a request or keeps a store.
export const ok = () => location.pathname

export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const stored = (key: string) => sessionStorage.getItem(key) // expect: no-restricted-globals
