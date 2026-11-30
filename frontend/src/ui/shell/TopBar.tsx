import type { Route } from '../../core/routes'
import { format } from '../../core/routes'
import type { Lists } from '../../core/wire/session'
import { Logo } from '../kit/Logo'
import { ConnectionStatus } from './Connection'
import { JumpTo } from './JumpTo'
import { useLayout } from './layout'
import { navigate } from './router'

const AREAS: { label: string; route: Route; matches: Route['page'][] }[] = [
  { label: 'Sessions', route: { page: 'start' }, matches: ['start', 'session'] },
  { label: 'Automation', route: { page: 'automation' }, matches: ['automation'] },
  { label: 'Settings', route: { page: 'settings' }, matches: ['settings'] },
]

const Lines = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M2 4 H14 M2 8 H14 M2 12 H14" /></svg>
)

/** In a narrow window the session list opens over the page from here. */
function SessionListButton() {
  const layout = useLayout()
  return (
    <button type="button" className="btn btn-sm" aria-expanded={layout.railOpen} onClick={layout.railOpen ? layout.hideRail : layout.showRail}>
      <Lines />Session list
    </button>
  )
}

export function TopBar({ route, theme, lists }: { route: Route; theme: 'light' | 'dark'; lists?: Lists }) {
  const { narrow } = useLayout()
  const brand = <div className="brand"><Logo theme={theme} />Seal Harness</div>
  return (
    <header className="topbar">
      {narrow ? (
        <div className="topbar-line">
          <SessionListButton />
          {brand}
          <span className="push"><ConnectionStatus /></span>
        </div>
      ) : brand}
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
      <JumpTo lists={lists} openId={route.page === 'session' ? route.id : undefined} />
      {narrow ? null : <ConnectionStatus />}
    </header>
  )
}
