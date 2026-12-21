import { shareText, toolCallFigures } from './toolCalls'

describe('shareText', () => {
  it('writes a whole-number percent', () => {
    expect(shareText(33, 34)).toBe('97%')
    expect(shareText(1, 2)).toBe('50%')
  })

  it('says 0% and 100% exactly at the ends', () => {
    expect(shareText(0, 5)).toBe('0%')
    expect(shareText(5, 5)).toBe('100%')
  })

  it('never rounds a non-zero share to 0%, nor a non-whole share to 100%', () => {
    expect(shareText(1, 300)).toBe('<1%')
    expect(shareText(199, 200)).toBe('>99%')
    // 1 of 200 rounds to 1, not 0 - the edge only bites below half a percent.
    expect(shareText(1, 200)).toBe('1%')
  })

  it('gives 0 for nothing counted', () => {
    expect(shareText(0, 0)).toBe('0%')
  })
})

describe('toolCallFigures', () => {
  it('is null when there is no tally, or nothing was counted', () => {
    expect(toolCallFigures(null)).toBeNull()
    expect(toolCallFigures({ ok: 0, failed: 0 })).toBeNull()
  })

  it('gives the counts themselves, not shares of them', () => {
    const f = toolCallFigures({ ok: 33, failed: 1 })
    expect(f?.ok.text).toBe('33')
    expect(f?.failed.text).toBe('1')
  })

  it('puts the count and the share behind it in each tooltip', () => {
    const f = toolCallFigures({ ok: 33, failed: 1 })
    expect(f?.ok.title).toBe('33 of 34 tool calls succeeded (97%)')
    expect(f?.failed.title).toBe('1 of 34 tool calls failed (3%)')
  })

  it('keeps a zero count visible on both sides', () => {
    const allOk = toolCallFigures({ ok: 4, failed: 0 })
    expect(allOk?.ok.text).toBe('4')
    expect(allOk?.failed.text).toBe('0')
    const allFailed = toolCallFigures({ ok: 0, failed: 4 })
    expect(allFailed?.ok.text).toBe('0')
    expect(allFailed?.failed.text).toBe('4')
  })

  it('uses the <1% / >99% edges in the tooltip too', () => {
    const f = toolCallFigures({ ok: 1, failed: 299 })
    expect(f?.ok.text).toBe('1')
    expect(f?.failed.text).toBe('299')
    expect(f?.ok.title).toBe('1 of 300 tool calls succeeded (<1%)')
  })
})
