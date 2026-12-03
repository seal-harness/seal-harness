import { test } from '@playwright/test'
import { drawScene } from './scene.ts'
import { scenes } from './scene-list.ts'

for (const scene of scenes) {
  test(scene.name, async ({ page }) => {
    const r = await drawScene(page, scene)
    test.info().annotations.push({ type: 'differing pixels', description: `${r.differing} of ${r.total}` })
    test.info().annotations.push({ type: r.verdict.status, description: r.verdict.reason })
  })
}
