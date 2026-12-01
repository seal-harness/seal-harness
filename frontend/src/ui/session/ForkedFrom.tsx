import { format, type Route } from '../../core/routes'
import { navigate } from '../shell/router'

/** The way back from a forked session to the one it was forked from. */
export function ForkedFrom({ id, title }: { id: string; title: string | null }) {
  const to: Route = { page: 'session', id }
  return (
    <a href={format(to)} className="t-meta nowrap" onClick={(e) => { e.preventDefault(); navigate(to) }}>
      Forked from {title ?? 'the original session'}
    </a>
  )
}
