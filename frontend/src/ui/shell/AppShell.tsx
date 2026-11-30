import type { ReactNode } from 'react'
import type { Route } from '../../core/routes'
import type { Lists } from '../../core/wire/session'
import { TopBar } from './TopBar'

export function AppShell({ route, theme, lists, children }: { route: Route; theme: 'light' | 'dark'; lists?: Lists; children: ReactNode }) {
  return (
    <div className={`seal-app seal seal-${theme} app`}>
      <TopBar route={route} theme={theme} lists={lists} />
      <div className="body">{children}</div>
    </div>
  )
}
