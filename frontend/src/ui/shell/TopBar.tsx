import type { Route } from '../../core/routes'
import { format } from '../../core/routes'
import type { Lists } from '../../core/wire/session'
import { Logo } from '../kit/Logo'
import { ConnectionStatus } from './Connection'
import { JumpTo } from './JumpTo'
import { navigate } from './router'

const AREAS: { label: string; route: Route; matches: Route['page'][] }[] = [
  { label: 'Sessions', route: { page: 'start' }, matches: ['start', 'session'] },
  { label: 'Automation', route: { page: 'automation' }, matches: ['automation'] },
  { label: 'Settings', route: { page: 'settings' }, matches: ['settings'] },
]

export function TopBar({ route, theme, lists }: { route: Route; theme: 'light' | 'dark'; lists?: Lists }) {
  return (
    <header className="topbar">
      <div className="brand"><Logo theme={theme} />Seal Harness</div>
      <nav className="nav" aria-label="Main">
        {AREAS.map((a) => {
          const active = a.matches.includes(route.page)
          return (
            <a
              key={a.label}
              href={format(a.route)}
              className={active ? 'nav-item is-active' : 'nav-item'}
              aria-current={active ? 'page' : undefined}
              onClick={(e) => { e.preventDefault(); navigate(a.route) }}
            >
              {a.label}
            </a>
          )
        })}
      </nav>
      <JumpTo lists={lists} />
      <ConnectionStatus />
    </header>
  )
}
