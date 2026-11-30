import type { Route } from '../../core/routes'
import { format } from '../../core/routes'
import type { Lists } from '../../core/wire/session'
import { Logo } from '../kit/Logo'
import { badgeCount, useProblemsSummary } from '../problems/context'
import { HealthButton } from '../problems/HealthButton'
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

/** Shown only when the server offers Problems; the count is the server's own number. */
function ProblemsItem({ active }: { active: boolean }) {
  const p = useProblemsSummary()
  if (!p.offered) return null
  const n = p.count
  const label = n === null ? undefined : `${n} unresolved${p.current ? '' : ', may be out of date'}`
  return (
    <a
      href={format({ page: 'problems' })}
      className={active ? 'nav-item is-active' : 'nav-item'}
      aria-current={active ? 'page' : undefined}
      onClick={(e) => { e.preventDefault(); navigate({ page: 'problems' }) }}
    >
      Problems
      {n !== null && n > 0 && (p.current
        ? <span className="badge badge-bad" role="img" aria-label={label}>{badgeCount(n)}</span>
        : <span className="muted" role="img" aria-label={label} title="May be out of date">{badgeCount(n)}</span>)}
    </a>
  )
}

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
          <span className="push"><HealthButton /></span>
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
        <ProblemsItem active={route.page === 'problems'} />
      </nav>
      <JumpTo lists={lists} openId={route.page === 'session' ? route.id : undefined} />
      {narrow ? null : <HealthButton />}
    </header>
  )
}
