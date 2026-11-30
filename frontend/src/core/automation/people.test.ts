import { checkPhone, checkTelegramId } from './people'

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
