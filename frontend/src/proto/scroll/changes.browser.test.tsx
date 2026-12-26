import { describe, expect, it } from 'vitest'
import { createScrollController } from '../../core/scroll/controller'
import * as check from './scenarios'

const make = () => createScrollController()

describe('changes in size', () => {
  it('a last row that shrinks while following stays at the end and keeps following', async () => {
    expect(await check.shrinkAtEnd(make)).toBeLessThanOrEqual(1)
  })

  it.each([1, 2])('a step above the view opening and closing moves nothing (seed %i)', async (seed) => {
    expect(await check.stepAboveOpensAndCloses(make, seed)).toBeLessThanOrEqual(1)
  })

  it('a window resize while reading keeps the top of the view', async () => {
    expect(await check.resizeWhileReading(make)).toBeLessThanOrEqual(1)
  })

  it('a window resize while following keeps the end in view', async () => {
    expect(await check.resizeWhileFollowing(make)).toBeLessThanOrEqual(1)
  })

  it('reading inside a message taller than the screen while it grows and rows above go', async () => {
    expect(await check.tallMessageReadInMiddle(make)).toBeLessThanOrEqual(1)
  })
})

describe('mixed steps while reading', () => {
  it.each([11, 12])('the content moves only with the reader (seed %i)', async (seed) => {
    expect(await check.randomSteps(make, seed)).toBeLessThanOrEqual(1)
  })
})
