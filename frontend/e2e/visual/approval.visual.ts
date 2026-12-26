import { expect, test } from '@playwright/test'
import { judge, problemsOf, readApprovals } from './approval.ts'
import { NOTES } from './notes.ts'
import { sceneNames } from './scene-list.ts'
import { sameBrowser } from './setup.ts'

const A = 'a'.repeat(64)
const B = 'b'.repeat(64)
const approved = { sha256: A, by: 'Owner', date: '2026-12-01', why: 'Problems page not built yet' }

test.describe('the gate', () => {
  test('passes the approved screenshot', () => {
    expect(judge('WorkSession.light', A, 5000, { 'WorkSession.light': approved }).status).toBe('pass')
  })

  test('fails a screenshot that changed after approval, by a single byte', () => {
    const v = judge('WorkSession.light', B, 5000, { 'WorkSession.light': approved })
    expect(v.status).toBe('fail')
    expect(v.reason).toContain('changed since Owner approved it on 2026-12-01')
  })

  test('fails an approved screenshot that now equals the reference, until the approval is updated', () => {
    expect(judge('WorkSession.light', B, 0, { 'WorkSession.light': approved }).status).toBe('fail')
  })

  test('fails an entry without an approver, even with the right hash', () => {
    for (const by of [undefined, '', '   ']) {
      const v = judge('WorkSession.light', A, 5000, { 'WorkSession.light': { ...approved, by } })
      expect(v.status).toBe('fail')
      expect(v.reason).toContain('names no approver')
    }
  })

  test('fails an entry without a reason or date', () => {
    expect(judge('SetSkills.light', A, 1, { 'SetSkills.light': { ...approved, why: '' } }).status).toBe('fail')
    expect(judge('SetSkills.light', A, 1, { 'SetSkills.light': { ...approved, date: 'today' } }).status).toBe('fail')
  })

  test('only reports an unapproved scene that differs, light or dark', () => {
    expect(judge('SetSkills.light', A, 10, {}).status).toBe('report')
    expect(judge('SetSkills.dark', A, 10, {}).status).toBe('report')
  })

  test('passes an unapproved scene equal to its reference', () => {
    expect(judge('SetSkills.dark', A, 0, {})).toEqual({ status: 'pass', reason: 'equals the reference' })
  })

  test('gates an approved dark scene like a light one', () => {
    expect(judge('SetSkills.dark', B, 10, { 'SetSkills.dark': approved }).status).toBe('fail')
  })
})

test('the run stops on a Chromium other than the references\'', () => {
  expect(sameBrowser('chromium 156.0.8078.4', 'chromium 156.0.8078.4')).toBeNull()
  expect(sameBrowser('chromium 157.0.1.0', 'chromium 156.0.8078.4')).toContain('drawn with chromium 156.0.8078.4')
})

test('approved.json names only known scenes, each with a complete entry', () => {
  const names = new Set(sceneNames())
  for (const [scene, entry] of Object.entries(readApprovals())) {
    expect(names, `approved.json: ${scene}`).toContain(scene)
    expect(problemsOf(entry), `approved.json: ${scene}`).toEqual([])
  }
})

test('the explanations name only known scenes', () => {
  const names = new Set(sceneNames())
  for (const section of NOTES) for (const s of section.scenes) expect(names, section.title).toContain(s)
})
