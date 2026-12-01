import { useId, type MouseEvent } from 'react'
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
  { section: 'attachments', label: 'Attachments', group: 'Sessions' },
  { section: 'appearance', label: 'Appearance', group: 'This browser' },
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

/** In a narrow window the menu becomes one select above the list, as "Settings area". */
export function SubNavSelect<T extends string>({ label, options, active, onChoose }: {
  label: string
  options: { value: T; label: string }[]
  active: T
  onChoose: (value: T) => void
}) {
  const id = useId()
  return (
    <div style={{ padding: 16 }}>
      <div className="field">
        <label htmlFor={id}>{label}</label>
        <select id={id} className="select" value={active} onChange={(e) => {
          const chosen = options.find((o) => o.value === e.target.value)
          if (chosen) onChoose(chosen.value)
        }}>
          {options.map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}
        </select>
      </div>
    </div>
  )
}
