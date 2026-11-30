import { expect, test } from '@playwright/test'
import { cacheSession } from './fixtures.ts'
import { drawScene, type Scene } from './scene.ts'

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
]

for (const scene of scenes) {
  test(scene.name, async ({ page }) => {
    const r = await drawScene(page, scene)
    test.info().annotations.push({ type: 'differing pixels', description: `${r.differing} of ${r.total}` })
  })
}
