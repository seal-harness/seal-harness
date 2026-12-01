/**
 * Every scene the visual check draws: the app at one reference's size, from
 * fixed example data. scenes.visual.ts runs them; the report and the approve
 * command use the names.
 */
import { expect } from '@playwright/test'
import {
  AGENTS, appApi, cacheSession, failedSession, forkDraft, NIGHTLY_WITH_NEXT, NO_SESSIONS, quietStream, SCHEDULES, SIGN_IN_NEEDED, SKILLS, PROVIDERS,
} from './fixtures.ts'
import type { Scene } from './scene.ts'

const heading = (name: string) => async (page: import('@playwright/test').Page) =>
  expect(page.getByRole('heading', { name }).first()).toBeVisible()

export const scenes: Scene[] = [
  {
    name: 'WorkSession.light',
    path: '/sessions/s-cache?ui=new',
    ...cacheSession,
    ready: async (page) => {
      await expect(page.getByRole('heading', { level: 1 })).toHaveText('Cache provider model list')
      await expect(page.getByText('Do you want me to update the pull request description')).toBeVisible()
      await expect(page.getByText('Tests first, as promised')).toBeVisible()
    },
  },
  {
    name: 'WorkSessionFailed.light',
    path: '/sessions/s-nightly?ui=new',
    ...failedSession,
    ready: async (page) => {
      await expect(page.getByRole('heading', { level: 1 })).toHaveText('Nightly dependency check')
      await expect(page.getByRole('article', { name: 'Turn failed' }).getByRole('button', { name: 'Send again' })).toBeVisible()
    },
  },
  {
    name: 'WorkFork.light',
    path: '/sessions/s-cache/fork/2?ui=new',
    ...forkDraft,
    ready: async (page) => {
      await expect(page.getByRole('heading', { level: 1 })).toHaveText('Fork of Cache provider model list')
      await expect(page.getByText('Tests first, as promised')).toBeVisible()
    },
  },
  {
    name: 'WorkFirstSession.light',
    path: '/?ui=new',
    api: { ...appApi(NO_SESSIONS), 'GET /api/agents': AGENTS, 'GET /api/providers': PROVIDERS, 'GET /api/providers/all': PROVIDERS },
    stream: quietStream,
    ready: async (page) => {
      await expect(page.getByText('No sessions yet.')).toBeVisible()
      await expect(page.getByRole('heading', { name: 'What should the agent do?' })).toBeVisible()
    },
  },
  {
    name: 'SetSkills.light',
    path: '/settings/skills?ui=new',
    api: { ...appApi(), 'GET /api/skills': SKILLS },
    stream: quietStream,
    ready: async (page) => { await expect(page.getByRole('textbox').filter({ hasText: '# Commit message' })).toBeVisible() },
  },
  {
    name: 'AutoSchedules.light',
    path: '/automation/schedules?ui=new',
    api: { ...appApi(), 'GET /api/cron': SCHEDULES, 'GET /api/cron/n1': NIGHTLY_WITH_NEXT, 'GET /api/agents': AGENTS },
    stream: quietStream,
    ready: async (page) => { await expect(page.getByText('Check the dependencies of seal-harness')).toBeVisible() },
  },
  {
    name: 'OnbSignIn.light',
    path: '/?ui=new',
    api: { 'GET /api/auth/status': SIGN_IN_NEEDED },
    stream: {},
    ready: heading('Sign in to Seal Harness'),
  },
]

// The narrow layouts: under 1,100 px the session list opens from the top bar; under 800 px list and editor are two steps.
const agentsApi = { ...appApi(), 'GET /api/agents': AGENTS }
scenes.push(
  { ...scenes[0]!, name: 'WorkNarrow.light' },
  {
    ...scenes[0]!,
    name: 'WorkNarrowList.light',
    act: async (page) => { await page.getByRole('button', { name: 'Session list', exact: true }).click() },
    ready: async (page) => { await expect(page.getByRole('dialog', { name: 'Session list' }).getByText('Cache provider model list')).toBeVisible() },
  },
  {
    name: 'SetNarrowList.light',
    path: '/settings/agents?ui=new',
    api: agentsApi,
    stream: quietStream,
    ready: async (page) => { await expect(page.getByRole('region', { name: 'Agents' }).getByRole('button', { name: /seal-coder/ })).toBeVisible() },
  },
  {
    name: 'SetNarrowEditor.light',
    path: '/settings/agents?ui=new',
    api: agentsApi,
    stream: quietStream,
    act: async (page) => { await page.getByRole('region', { name: 'Agents' }).getByRole('button', { name: /seal-coder/ }).click() },
    ready: heading('seal-coder'),
  },
)

// The dark theme: the same scenes with the system set to dark, against the derived dark references.
for (const name of ['WorkSession', 'WorkFirstSession', 'SetSkills', 'AutoSchedules', 'OnbSignIn', 'WorkNarrow', 'SetNarrowList', 'SetNarrowEditor']) {
  const light = scenes.find((s) => s.name === `${name}.light`)
  if (light) scenes.push({ ...light, name: `${name}.dark` })
}

export const sceneNames = (): string[] => scenes.map((s) => s.name)
