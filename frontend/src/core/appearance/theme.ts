/**
 * Light or dark: the theme this browser chose, kept across tabs and
 * restarts. Every open tab of the browser takes a new choice at once.
 *
 *   const appearance = appearanceFor(ports.sharedStore)
 *   appearance.choose('dark')
 *   appearance.get()            { choice, kept }: kept is false when the browser refused to store it
 *   themeFor(choice, systemIsDark)
 */

import type { SharedKeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

export type ThemeChoice = 'system' | 'light' | 'dark'
export type Theme = 'light' | 'dark'

/** Where the choice is kept. The page's first paint reads it too, before the app loads. */
export const THEME_KEY = 'seal.theme'

/** The choices in the order offered, with what each one does. */
export const CHOICES: readonly { choice: ThemeChoice; label: string; about: string }[] = [
  { choice: 'system', label: 'System', about: 'Light or dark as this computer is set, and changes with it.' },
  { choice: 'light', label: 'Light', about: 'Always light.' },
  { choice: 'dark', label: 'Dark', about: 'Always dark.' },
]

export type Appearance = Store<{ choice: ThemeChoice; kept: boolean }> & { choose(choice: ThemeChoice): void }

/** A stored choice; anything but light or dark means the system's. */
export function readChoice(stored: string | null): ThemeChoice {
  return stored === 'light' || stored === 'dark' ? stored : 'system'
}

export function themeFor(choice: ThemeChoice, systemIsDark: boolean): Theme {
  if (choice === 'system') return systemIsDark ? 'dark' : 'light'
  return choice
}

export function createAppearance(storage: SharedKeyValuePort): Appearance {
  const store = createStore({ choice: readChoice(storage.get(THEME_KEY)), kept: true })
  storage.onChange((key) => {
    if (key === null || key === THEME_KEY) store.set({ choice: readChoice(storage.get(THEME_KEY)), kept: true })
  })
  return {
    get: store.get,
    subscribe: store.subscribe,
    choose(choice) {
      let kept = true
      try {
        if (choice === 'system') storage.remove(THEME_KEY)
        else storage.set(THEME_KEY, choice)
      } catch {
        kept = false
      }
      store.set({ choice, kept })
    },
  }
}

const shared = new WeakMap<SharedKeyValuePort, Appearance>()

/** The one appearance for this storage, so every part of the page agrees. */
export function appearanceFor(storage: SharedKeyValuePort): Appearance {
  let a = shared.get(storage)
  if (!a) {
    a = createAppearance(storage)
    shared.set(storage, a)
  }
  return a
}
