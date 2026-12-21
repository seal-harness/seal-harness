import type { SettingsSection } from '../../core/routes'
import { useLayout } from '../shell/layout'
import { AccessPage } from './AccessPage'
import { AgentsPage } from './AgentsPage'
import { AppearancePage } from './AppearancePage'
import { AttachmentsPage } from './AttachmentsPage'
import { ContextPage } from './ContextPage'
import { ProvidersPage } from './ProvidersPage'
import { RepositoriesPage } from './RepositoriesPage'
import { SecretsPage } from './SecretsPage'
import { SkillsPage } from './SkillsPage'
import { EditorEmpty } from './states'
import { TwoSteps } from './steps'
import { menuLabel, SettingsMenu } from './SubNav'

const ROW = { flexDirection: 'row' } as const

export function SettingsPage({ section = 'agents' }: { section?: SettingsSection }) {
  const { slim } = useLayout()
  const known = menuLabel(section)
  const page = section === 'agents' ? <AgentsPage />
    : section === 'skills' ? <SkillsPage />
    : section === 'providers' ? <ProvidersPage />
    : section === 'repositories' ? <RepositoriesPage />
    : section === 'secrets' ? <SecretsPage />
    : section === 'access' ? <AccessPage />
    : null
  return (
    <main className="main" style={slim ? undefined : ROW} aria-label="Settings">
      <SettingsMenu active={section} />
      {section === 'attachments' ? <AttachmentsPage />
        : section === 'context' ? <ContextPage />
        : section === 'appearance' ? <AppearancePage />
        : page && known ? <TwoSteps key={section} label={known}>{page}</TwoSteps>
        : <EditorEmpty text={known ? '' : 'This part of the settings is not in the new app yet.'} />}
    </main>
  )
}
