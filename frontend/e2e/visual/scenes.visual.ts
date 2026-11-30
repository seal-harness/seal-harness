import { expect, test } from '@playwright/test'
import {
  AGENTS, appApi, cacheSession, NIGHTLY_WITH_NEXT, NO_SESSIONS, quietStream, SCHEDULES, SIGN_IN_NEEDED, SKILLS, PROVIDERS,
} from './fixtures.ts'
import { drawScene, type Scene } from './scene.ts'

const heading = (name: string) => async (page: import('@playwright/test').Page) =>
  expect(page.getByRole('heading', { name }).first()).toBeVisible()

const scenes: Scene[] = [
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
    name: 'WorkFirstSession.light',
    path: '/?ui=new',
    api: { ...appApi(NO_SESSIONS), 'GET /api/agents': AGENTS, 'GET /api/providers': PROVIDERS },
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

for (const scene of scenes) {
  test(scene.name, async ({ page }) => {
    const r = await drawScene(page, scene)
    test.info().annotations.push({ type: 'differing pixels', description: `${r.differing} of ${r.total}` })
  })
}
