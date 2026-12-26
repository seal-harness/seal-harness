import { useSyncExternalStore } from 'react'
import { format, normalAddress, parse, type Route } from '../../core/routes'

// The address bar is the one source of the current route.
let current: Route = parse(window.location.pathname, window.location.search)
const listeners = new Set<() => void>()

function publish(): void {
  current = parse(window.location.pathname, window.location.search)
  listeners.forEach((fn) => fn())
}

window.addEventListener('popstate', publish)

/** Rewrite an old or unusual address to the route's own, without a new history entry. */
export function normaliseAddress(): void {
  const to = normalAddress(current, window.location.pathname, window.location.search)
  if (to !== null) window.history.replaceState(null, '', to + window.location.hash)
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

/** Go to `route` in place of the current address, as when an old address leads on. */
export function redirect(route: Route): void {
  window.history.replaceState(null, '', format(route) + window.location.search)
  publish()
}
