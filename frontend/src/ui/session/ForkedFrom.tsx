import type { Route } from '../../core/routes'
import { AppLink } from '../kit/AppLink'

/** The way back from a forked session to the one it was forked from. */
export function ForkedFrom({ id, title }: { id: string; title: string | null }) {
  const to: Route = { page: 'session', id }
  return (
    <AppLink to={to} className="t-meta nowrap">
      Forked from {title ?? 'the original session'}
    </AppLink>
  )
}
