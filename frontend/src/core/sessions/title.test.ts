import { titleChange } from './title'

it('saves a changed title, trimmed', () => {
  expect(titleChange('  Fix the parser ', null)).toEqual({ description: 'Fix the parser' })
  expect(titleChange('New', 'Old')).toEqual({ description: 'New' })
})

it('an empty title clears the one given, so Seal names the session again', () => {
  expect(titleChange('   ', 'Old')).toEqual({ description: null })
})

it('an unchanged title saves nothing', () => {
  expect(titleChange('Old ', 'Old')).toBeNull()
  expect(titleChange('', null)).toBeNull()
})
