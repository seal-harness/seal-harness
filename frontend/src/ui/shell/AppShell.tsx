import type { ReactNode } from 'react'
import type { Route } from '../../core/routes'
import { TopBar } from './TopBar'

export function AppShell({ route, theme, children }: { route: Route; theme: 'light' | 'dark'; children: ReactNode }) {
  return (
    <div className={`seal-app seal seal-${theme} app`}>
      <TopBar route={route} theme={theme} />
      <div className="body">{children}</div>
    </div>
  )
}
