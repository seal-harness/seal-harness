// The report dialog may not send anything either: no api module, no upload.
export const fetched = (url: string) => fetch(url) // expect: no-restricted-globals

export const viaApi = () => import('../../api/version') // expect: no-restricted-imports

export const upload = (ports: { upload(x: unknown): unknown }, bytes: Blob) =>
  ports.upload({ path: '/api/x', bytes }) // expect: no-restricted-properties
