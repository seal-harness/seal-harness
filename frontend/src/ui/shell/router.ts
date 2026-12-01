import { useSyncExternalStore } from 'react'
import { format, parse, type Route } from '../../core/routes'

// The address bar is the one source of the current route.
let current: Route = parse(window.location.pathname, window.location.search)
const listeners = new Set<() => void>()

function publish(): void {
  current = parse(window.location.pathname, window.location.search)
  listeners.forEach((fn) => fn())
}

window.addEventListener('popstate', publish)

/** Rewrite an old or unusual path to the route's own path, without a new history entry. */
export function normaliseAddress(): void {
  const path = format(current)
  // Today's files address keeps its path in the query; the route's own address keeps it in the path.
  const query = new URLSearchParams(window.location.search)
  const oldFiles = current.page === 'files' && query.has('path')
  if (oldFiles) query.delete('path')
  if (path !== window.location.pathname || oldFiles) {
    const search = query.size > 0 ? `?${query.toString()}` : ''
    window.history.replaceState(null, '', path + (oldFiles ? search : window.location.search) + window.location.hash)
  }
}

export function navigate(route: Route): void {
  window.history.pushState(null, '', format(route))
  publish()
}

export function useRoute(): Route {
  return useSyncExternalStore(
    (fn) => (listeners.add(fn), () => listeners.delete(fn)),
    () => current,
  )
}
