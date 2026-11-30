import type { SettingsSection } from '../../core/routes'
import { AgentsPage } from './AgentsPage'
import { EditorEmpty } from './states'
import { SECTIONS, SubNav } from './SubNav'

const ROW = { flexDirection: 'row' } as const

export function SettingsPage({ section = 'agents' }: { section?: SettingsSection }) {
  const known = SECTIONS.some((s) => s.section === section)
  return (
    <main className="main" style={ROW} aria-label="Settings">
      <SubNav active={section} />
      {section === 'agents' ? <AgentsPage />
        : <EditorEmpty text={known ? '' : 'This part of the settings is not in the new app yet.'} />}
    </main>
  )
}
