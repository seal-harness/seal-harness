import { describe, expect, it } from 'vitest'
import { JUMP_MS, jumpPosition, jumpStart } from './jump'

describe('the jump to the latest message', () => {
  it('starts where the reader is when the end is near', () => {
    expect(jumpStart(900, 1200, 400)).toBe(900)
  })

  it('starts two screens above the end however long the conversation is', () => {
    expect(jumpStart(0, 100_000, 400)).toBe(99_200)
    expect(jumpStart(0, 1_000_000, 400)).toBe(999_200)
  })

  it('moves towards the end as it is now, never past it, and ends there', () => {
    const steps = [0, 50, 100, 150, 200, 250].map((t) => jumpPosition(0, 1000 + t, t)!)
    steps.forEach((top, i) => {
      expect(top).toBeLessThanOrEqual(1000 + i * 50)
      if (i > 0) expect(top).toBeGreaterThan(steps[i - 1]!)
    })
    expect(jumpPosition(0, 2000, JUMP_MS)).toBeNull()
  })

  it('is over at once when it is already at the end', () => {
    expect(jumpPosition(500, 500, 0)).toBeNull()
  })
})
