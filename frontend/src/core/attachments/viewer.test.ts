import { positionText, stepImage } from './viewer'

it('steps through the images and wraps around at either end', () => {
  expect(stepImage(0, 3, 1)).toBe(1)
  expect(stepImage(2, 3, 1)).toBe(0)
  expect(stepImage(0, 3, -1)).toBe(2)
  expect(stepImage(0, 1, 1)).toBe(0)
})

it('says where the shown image is among them', () => {
  expect(positionText(1, 3)).toBe('2 of 3')
})
