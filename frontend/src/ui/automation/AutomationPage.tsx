import { useLayout } from '../shell/layout'
import { navigate } from '../shell/router'
import { TwoSteps } from '../settings/steps'
import { SubNavSelect } from '../settings/SubNav'
import { AutomationNav, SECTIONS, type AutomationSection } from './AutomationNav'
import { ChannelsPage } from './ChannelsPage'
import { SchedulesPage } from './SchedulesPage'

const ROW = { flexDirection: 'row' } as const

/** Automation: schedules that message an agent, and chat channels. */
export function AutomationPage({ section = 'schedules' }: { section?: AutomationSection }) {
  const { slim } = useLayout()
  const label = section === 'channels' ? 'Channels' : 'Schedules'
  return (
    <main className="main" style={slim ? undefined : ROW} aria-label="Automation">
      {slim ? (
        <SubNavSelect
          label="Automation area"
          options={SECTIONS.map((s) => ({ value: s.section, label: s.label }))}
          active={section}
          onChoose={(s) => navigate({ page: 'automation', section: s })}
        />
      ) : <AutomationNav active={section} />}
      <TwoSteps key={section} label={label}>{section === 'channels' ? <ChannelsPage /> : <SchedulesPage />}</TwoSteps>
    </main>
  )
}
