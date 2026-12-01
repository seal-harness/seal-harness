import type { SettingsSection } from '../../core/routes'
import { useLayout } from '../shell/layout'
import { navigate } from '../shell/router'
import { AccessPage } from './AccessPage'
import { AgentsPage } from './AgentsPage'
import { AppearancePage } from './AppearancePage'
import { AttachmentsPage } from './AttachmentsPage'
import { ProvidersPage } from './ProvidersPage'
import { RepositoriesPage } from './RepositoriesPage'
import { SecretsPage } from './SecretsPage'
import { SkillsPage } from './SkillsPage'
import { EditorEmpty } from './states'
import { TwoSteps } from './steps'
import { SECTIONS, SubNav, SubNavSelect } from './SubNav'

const ROW = { flexDirection: 'row' } as const

export function SettingsPage({ section = 'agents' }: { section?: SettingsSection }) {
  const { slim } = useLayout()
  const known = SECTIONS.find((s) => s.section === section)
  const page = section === 'agents' ? <AgentsPage />
    : section === 'skills' ? <SkillsPage />
    : section === 'providers' ? <ProvidersPage />
    : section === 'repositories' ? <RepositoriesPage />
    : section === 'secrets' ? <SecretsPage />
    : section === 'access' ? <AccessPage />
    : null
  return (
    <main className="main" style={slim ? undefined : ROW} aria-label="Settings">
      {slim ? (
        <SubNavSelect
          label="Settings area"
          options={SECTIONS.map((s) => ({ value: s.section, label: s.label }))}
          active={section}
          onChoose={(s) => navigate({ page: 'settings', section: s })}
        />
      ) : <SubNav active={section} />}
      {section === 'attachments' ? <AttachmentsPage />
        : section === 'appearance' ? <AppearancePage />
        : page && known ? <TwoSteps key={section} label={known.label}>{page}</TwoSteps>
        : <EditorEmpty text={known ? '' : 'This part of the settings is not in the new app yet.'} />}
    </main>
  )
}
