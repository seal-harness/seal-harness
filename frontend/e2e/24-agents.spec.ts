import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })
const list = (page: Page, name: 'Agents' | 'Skills') => settings(page).getByRole('region', { name })

/** The ids of the agents the gateway lists, and the one new sessions use. */
async function stored(page: Page): Promise<{ ids: string[]; def: string | null }> {
  const agents = (await (await page.request.get('/api/agents')).json()) as { id: string }[]
  const def = (await (await page.request.get('/api/agents/default')).json()) as { agent: string | null }
  return { ids: agents.map((a) => a.id), def: def.agent }
}

test('an agent is created, edited, renamed into another group, made the default and deleted', async ({ page }) => {
  const id = `e2e-ag${Date.now()}`
  const group = `e2e-team${Date.now()}`
  try {
    await page.goto('/settings/agents?ui=new')
    await expect(list(page, 'Agents')).toHaveAttribute('data-loaded', 'true')
    await list(page, 'Agents').getByRole('button', { name: 'New agent' }).click()
    const create = settings(page).getByRole('button', { name: 'Create agent' })
    await page.getByLabel('Name', { exact: true }).fill('bad id')
    await expect(settings(page)).toContainText('A name uses only letters, digits, dashes and underscores.')
    await expect(create).toBeDisabled()
    await page.getByLabel('Name', { exact: true }).fill(id)
    await page.getByLabel('Group', { exact: true }).fill(group)
    await page.getByLabel('Display name').fill('E2E Reviewer')
    await page.getByLabel('Provider').selectOption('ollama')
    await expect(page.getByLabel('Provider').locator('option:checked')).toContainText('Ollama')
    await page.getByLabel('Model').fill('gemma4:12b')
    await page.getByLabel('Instructions').fill('You review changes.')
    await page.getByRole('radio', { name: 'Only the ones ticked' }).check()
    await expect(settings(page)).toContainText('Tick at least one tool, or allow all tools.')
    await page.getByRole('checkbox', { name: 'FILE_READ' }).check()
    await create.click()

    // The list shows it by its display name under its group heading, with a count, and the heading folds.
    const heading = list(page, 'Agents').getByRole('button', { name: new RegExp(group) })
    await expect(heading).toContainText('1')
    const row = list(page, 'Agents').getByRole('button', { name: /E2E Reviewer/ })
    await expect(row).toContainText(`${id} · ollama · gemma4:12b`)
    await heading.click()
    await expect(heading).toHaveAttribute('aria-expanded', 'false')
    await expect(row).toHaveCount(0)
    await heading.click()
    await expect(row).toBeVisible()
    await expect(settings(page).getByRole('heading', { name: 'E2E Reviewer' })).toBeVisible()
    const made = (await (await page.request.get(`/api/agents/${id}`)).json()) as Record<string, unknown>
    expect(made).toMatchObject({ id, displayName: 'E2E Reviewer', provider: 'ollama', model: 'gemma4:12b', system: 'You review changes.', tools: ['FILE_READ'], group })

    // Made the default, then renamed into another group: the default follows and no empty group is left listed.
    const useIt = page.getByRole('checkbox', { name: 'Use this agent for new sessions' })
    // The box follows what Seal stores, so it turns on once Seal has the change.
    await useIt.click()
    await expect(useIt).toBeChecked()
    await expect(row).toContainText('Default')
    expect((await stored(page)).def).toBe(id)
    await page.getByLabel('Name', { exact: true }).fill(`${id}-b`)
    await page.getByLabel('Group', { exact: true }).fill(`${group}-b`)
    await expect(row).toContainText('Unsaved')
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(list(page, 'Agents').getByRole('button', { name: new RegExp(`${group}-b`) })).toBeVisible()
    await expect(list(page, 'Agents').getByRole('button', { name: new RegExp(`^${group}\\d+$`) })).toHaveCount(0)
    const after = await stored(page)
    expect(after.ids).toContain(`${id}-b`)
    expect(after.ids).not.toContain(id)
    expect(after.ids).not.toContain(group)
    expect(after.def).toBe(`${id}-b`)
    await expect(page.getByLabel('Name', { exact: true })).toHaveValue(`${id}-b`)

    // The default is cleared again, then the agent is deleted after a confirm.
    await useIt.click()
    await expect(useIt).not.toBeChecked()
    expect((await stored(page)).def).toBeNull()
    await settings(page).getByRole('button', { name: 'Delete agent' }).click()
    await page.getByRole('dialog').getByRole('button', { name: 'Delete agent' }).click()
    await expect(list(page, 'Agents').getByRole('button', { name: /E2E Reviewer/ })).toHaveCount(0)
    const gone = await stored(page)
    expect(gone.ids.filter((x) => x.startsWith(id) || x.startsWith(group))).toEqual([])
  } finally {
    await page.request.put('/api/agents/default', { data: { agent: null } })
    await page.request.delete(`/api/agents/${id}`)
    await page.request.delete(`/api/agents/${id}-b`)
  }
})

test('a new skill can be given a group, and group headings fold and show a count', async ({ page }) => {
  const name = `e2e-sk${Date.now()}`
  const group = `e2e-grp${Date.now()}`
  await page.goto('/settings/skills?ui=new')
  await expect(list(page, 'Skills')).toHaveAttribute('data-loaded', 'true')
  await list(page, 'Skills').getByRole('button', { name: 'New skill' }).click()
  await page.getByLabel('Name', { exact: true }).fill(name)
  await page.getByLabel('Group', { exact: true }).fill(group)
  await page.getByLabel('Description').fill('Grouped from the form')
  await page.getByLabel('Instructions').fill('Do it well.')
  await settings(page).getByRole('button', { name: 'Create skill' }).click()
  await expect(settings(page).getByRole('heading', { name })).toBeVisible()
  const heading = list(page, 'Skills').getByRole('button', { name: new RegExp(group) })
  await expect(heading).toContainText('1')
  const row = list(page, 'Skills').getByRole('button', { name: new RegExp(name) })
  await expect(row).toBeVisible()
  await heading.click()
  await expect(row).toHaveCount(0)
  const skills = (await (await page.request.get('/api/skills')).json()) as { id: string; group: string | null }[]
  const made = skills.find((s) => s.id.endsWith(`/${name}`))
  expect(made?.group).toBe(group)
  if (made) await page.request.delete(`/api/skills/${encodeURIComponent(made.id)}`)
})
