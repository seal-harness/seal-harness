import { useId, type MouseEvent } from 'react'
import { format, type AutomationSection, type Route, type SettingsSection } from '../../core/routes'
import { useLayout } from '../shell/layout'
import { navigate } from '../shell/router'

export type MenuKey = SettingsSection | AutomationSection

type Entry = { key: MenuKey; label: string; route: Route; group?: string }

const settings = (section: SettingsSection, label: string, group?: string): Entry =>
  ({ key: section, label, group, route: { page: 'settings', section } })
const automation = (section: AutomationSection, label: string, group?: string): Entry =>
  ({ key: section, label, group, route: { page: 'automation', section } })

/** The settings menu in order, with its group headings: settings sections and the automation pages. */
export const MENU: Entry[] = [
  settings('agents', 'Agents'),
  settings('skills', 'Skills'),
  settings('providers', 'Providers', 'Connections'),
  settings('repositories', 'Repositories'),
  automation('schedules', 'Schedules', 'Automation'),
  automation('channels', 'Channels'),
  settings('secrets', 'Secrets', 'Security'),
  settings('access', 'Access'),
  settings('attachments', 'Attachments', 'Sessions'),
  settings('appearance', 'Appearance', 'This browser'),
]

/** The label of a menu entry. */
export function menuLabel(key: MenuKey): string | undefined {
  return MENU.find((m) => m.key === key)?.label
}

export function SubNav({ active }: { active: MenuKey }) {
  return (
    <nav className="subnav" aria-label="Settings">
      {MENU.map(({ key, label, group, route }) => {
        const on = key === active
        const open = (e: MouseEvent) => { e.preventDefault(); navigate(route) }
        return (
          <span key={key} style={{ display: 'contents' }}>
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

/** The settings menu: beside the page, or in a narrow window one select above the list, as "Settings area". */
export function SettingsMenu({ active }: { active: MenuKey }) {
  const { slim } = useLayout()
  if (!slim) return <SubNav active={active} />
  return (
    <SubNavSelect
      label="Settings area"
      options={MENU.map((m) => ({ value: m.key, label: m.label }))}
      active={active}
      onChoose={(key) => {
        const chosen = MENU.find((m) => m.key === key)
        if (chosen) navigate(chosen.route)
      }}
    />
  )
}

function SubNavSelect<T extends string>({ label, options, active, onChoose }: {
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
