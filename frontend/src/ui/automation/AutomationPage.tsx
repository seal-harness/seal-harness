import { AutomationNav, type AutomationSection } from './AutomationNav'
import { ChannelsPage } from './ChannelsPage'
import { SchedulesPage } from './SchedulesPage'

const ROW = { flexDirection: 'row' } as const

/** Automation: schedules that message an agent, and chat channels. */
export function AutomationPage({ section = 'schedules' }: { section?: AutomationSection }) {
  return (
    <main className="main" style={ROW} aria-label="Automation">
      <AutomationNav active={section} />
      {section === 'channels' ? <ChannelsPage /> : <SchedulesPage />}
    </main>
  )
}
