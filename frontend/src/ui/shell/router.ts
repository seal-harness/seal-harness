import { useSyncExternalStore } from 'react'
import { format, parse, type Route } from '../../core/routes'

// The address bar is the one source of the current route.
let current: Route = parse(window.location.pathname)
const listeners = new Set<() => void>()

function publish(): void {
  current = parse(window.location.pathname)
  listeners.forEach((fn) => fn())
}

window.addEventListener('popstate', publish)

/** Rewrite an old or unusual path to the route's own path, without a new history entry. */
export function normaliseAddress(): void {
  const path = format(current)
  if (path !== window.location.pathname) {
    window.history.replaceState(null, '', path + window.location.search + window.location.hash)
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
