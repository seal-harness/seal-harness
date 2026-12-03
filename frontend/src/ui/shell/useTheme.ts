import { useEffect } from 'react'
import { appearanceFor, themeFor, type Theme } from '../../core/appearance/theme'
import { usePorts, useStore } from '../bind/core'
import { useSystemTheme } from './useSystemTheme'

/** The theme to draw: this browser's choice, or the system's while it follows the system. */
export function useTheme(): Theme {
  const { choice } = useStore(appearanceFor(usePorts().sharedStore))
  const theme = themeFor(choice, useSystemTheme() === 'dark')
  // The page behind the app (scroll bars, the moment before it draws) matches too.
  useEffect(() => { document.documentElement.style.colorScheme = theme }, [theme])
  return theme
}
