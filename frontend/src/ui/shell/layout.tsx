import { createContext, useContext } from 'react'

/** How wide the app is drawn, and whether the session list is open over the page. */
export type Layout = {
  narrow: boolean
  slim: boolean
  railOpen: boolean
  showRail(): void
  hideRail(): void
}

export const LayoutContext = createContext<Layout>({
  narrow: false,
  slim: false,
  railOpen: false,
  showRail: () => undefined,
  hideRail: () => undefined,
})

export function useLayout(): Layout {
  return useContext(LayoutContext)
}
