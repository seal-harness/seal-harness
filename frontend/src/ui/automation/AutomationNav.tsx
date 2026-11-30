import type { MouseEvent } from 'react'
import { format, type Route } from '../../core/routes'
import { navigate } from '../shell/router'

export type AutomationSection = 'schedules' | 'channels'

export const SECTIONS: { section: AutomationSection; label: string }[] = [
  { section: 'schedules', label: 'Schedules' },
  { section: 'channels', label: 'Channels' },
]

export function AutomationNav({ active }: { active: AutomationSection }) {
  return (
    <nav className="subnav" aria-label="Automation">
      {SECTIONS.map(({ section, label }) => {
        const route: Route = { page: 'automation', section }
        const on = section === active
        const open = (e: MouseEvent) => { e.preventDefault(); navigate(route) }
        return (
          <a key={section} href={format(route)} className={on ? 'subnav-item is-active' : 'subnav-item'} aria-current={on ? 'page' : undefined} onClick={open}>
            {label}
          </a>
        )
      })}
    </nav>
  )
}
