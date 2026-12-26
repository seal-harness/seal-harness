import { useMemo, useState, type ReactNode } from 'react'
import { format, type Route } from '../../core/routes'
import { LayoutContext, type Layout } from './layout'
import { TopBar } from './TopBar'
import { useNarrow, useSlim } from './useNarrow'

export function AppShell({ route, theme, children }: { route: Route; theme: 'light' | 'dark'; children: ReactNode }) {
  const narrow = useNarrow()
  const slim = useSlim()
  const where = format(route)
  // The session list stays open only on the page it was opened from, so opening a session closes it.
  const [openAt, setOpenAt] = useState<string | null>(null)
  const railOpen = narrow && openAt === where
  const layout = useMemo<Layout>(() => ({
    narrow,
    slim,
    railOpen,
    showRail: () => setOpenAt(where),
    hideRail: () => setOpenAt(null),
  }), [narrow, slim, railOpen, where])
  const size = `${narrow ? ' is-narrow' : ''}${slim ? ' is-slim' : ''}`
  return (
    <LayoutContext.Provider value={layout}>
      <div className={`seal-app seal seal-${theme} app${size}`}>
        <TopBar route={route} theme={theme} />
        <div className="body">{children}</div>
      </div>
    </LayoutContext.Provider>
  )
}
