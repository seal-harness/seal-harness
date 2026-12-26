import { tokenFromHash } from '../../core/auth/passkey'

/**
 * Watch the address for an enrolment link (`#enroll=<token>`). The token is
 * removed from the address at once, so it never ends up in history, a
 * screenshot or a copied link. Returns a function that stops watching.
 */
export function watchEnrolLink(onToken: (token: string) => void): () => void {
  const read = () => {
    const token = tokenFromHash(window.location.hash)
    if (window.location.hash.startsWith('#enroll=')) {
      window.history.replaceState(null, '', window.location.pathname + window.location.search)
    }
    if (token) onToken(token)
  }
  read()
  window.addEventListener('hashchange', read)
  return () => window.removeEventListener('hashchange', read)
}
