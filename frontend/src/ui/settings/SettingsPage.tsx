import type { SettingsSection } from '../../core/routes'
import { AccessPage } from './AccessPage'
import { AgentsPage } from './AgentsPage'
import { ProvidersPage } from './ProvidersPage'
import { RepositoriesPage } from './RepositoriesPage'
import { SecretsPage } from './SecretsPage'
import { SkillsPage } from './SkillsPage'
import { EditorEmpty } from './states'
import { SECTIONS, SubNav } from './SubNav'

const ROW = { flexDirection: 'row' } as const

export function SettingsPage({ section = 'agents' }: { section?: SettingsSection }) {
  const known = SECTIONS.some((s) => s.section === section)
  return (
    <main className="main" style={ROW} aria-label="Settings">
      <SubNav active={section} />
      {section === 'agents' ? <AgentsPage />
        : section === 'skills' ? <SkillsPage />
        : section === 'providers' ? <ProvidersPage />
        : section === 'repositories' ? <RepositoriesPage />
        : section === 'secrets' ? <SecretsPage />
        : section === 'access' ? <AccessPage />
        : <EditorEmpty text={known ? '' : 'This part of the settings is not in the new app yet.'} />}
    </main>
  )
}
