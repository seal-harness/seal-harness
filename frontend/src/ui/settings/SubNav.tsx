import type { MouseEvent } from 'react'
import { format, type Route, type SettingsSection } from '../../core/routes'
import { navigate } from '../shell/router'

/** The settings sections this app has pages for, in menu order, with their group heading. */
export const SECTIONS: { section: SettingsSection; label: string; group?: string }[] = [
  { section: 'agents', label: 'Agents' },
  { section: 'skills', label: 'Skills' },
  { section: 'providers', label: 'Providers', group: 'Connections' },
  { section: 'repositories', label: 'Repositories' },
  { section: 'secrets', label: 'Secrets', group: 'Security' },
  { section: 'access', label: 'Access' },
]

export function SubNav({ active }: { active: SettingsSection }) {
  return (
    <nav className="subnav" aria-label="Settings">
      {SECTIONS.map(({ section, label, group }) => {
        const route: Route = { page: 'settings', section }
        const on = section === active
        const open = (e: MouseEvent) => { e.preventDefault(); navigate(route) }
        return (
          <span key={section} style={{ display: 'contents' }}>
            {group ? <div className="subnav-group">{group}</div> : null}
            <a href={format(route)} className={on ? 'subnav-item is-active' : 'subnav-item'} aria-current={on ? 'page' : undefined} onClick={open}>
              {label}
            </a>
          </span>
        )
      })}
    </nav>
  )
}
