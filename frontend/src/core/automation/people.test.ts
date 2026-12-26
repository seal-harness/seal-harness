import { checkPhone, checkSignalId, checkTelegramId } from './people'

it('a Telegram ID is digits only and listed once', () => {
  expect(checkTelegramId(' 100000003 ', [])).toEqual({ ok: true, value: '100000003' })
  expect(checkTelegramId('12a4', [])).toMatchObject({ ok: false, problem: expect.stringMatching(/digits only/) })
  expect(checkTelegramId('@mara', [])).toMatchObject({ ok: false })
  expect(checkTelegramId('', [])).toMatchObject({ ok: false, problem: 'Enter their Telegram ID.' })
  expect(checkTelegramId('100000001', ['100000001'])).toMatchObject({ ok: false, problem: expect.stringMatching(/already/) })
})

it('a phone number is written in international form', () => {
  expect(checkPhone('+44 7700 900188')).toEqual({ ok: true, value: '+447700900188' })
  expect(checkPhone('0049 (151) 234-5678')).toEqual({ ok: true, value: '+491512345678' })
  expect(checkPhone('07700 900188')).toMatchObject({ ok: false, problem: expect.stringMatching(/^Start with \+/) })
  expect(checkPhone('+44 7700')).toMatchObject({ ok: false, problem: expect.stringMatching(/Too short.*this has 6/) })
  expect(checkPhone('+1234567890123456')).toMatchObject({ ok: false, problem: expect.stringMatching(/Too long/) })
  expect(checkPhone('+44 77OO 900188')).toMatchObject({ ok: false, problem: expect.stringMatching(/only digits/) })
  expect(checkPhone('+447700900188', ['+447700900188'])).toMatchObject({ ok: false, problem: expect.stringMatching(/already/) })
})

it('a Signal account or sender is a phone number or a Signal UUID', () => {
  expect(checkSignalId('+44 7700 900188')).toEqual({ ok: true, value: '+447700900188' })
  expect(checkSignalId(' 3F2504E0-4F89-41D3-9A0C-0305E82C3301 ')).toEqual({ ok: true, value: '3f2504e0-4f89-41d3-9a0c-0305e82c3301' })
  expect(checkSignalId('uuid:3f2504e0-4f89-41d3-9a0c-0305e82c3301')).toEqual({ ok: true, value: 'uuid:3f2504e0-4f89-41d3-9a0c-0305e82c3301' })
  expect(checkSignalId('07700 900188')).toMatchObject({ ok: false, problem: expect.stringMatching(/UUID/) })
  expect(checkSignalId('uuid:nope')).toMatchObject({ ok: false })
  expect(checkSignalId('0049-151-2345678')).toEqual({ ok: true, value: '+491512345678' })
  expect(checkSignalId('3f2504e0-4f89-41d3-9a0c-0305e82c3301', ['3f2504e0-4f89-41d3-9a0c-0305e82c3301'])).toMatchObject({ ok: false, problem: expect.stringMatching(/already/) })
})
