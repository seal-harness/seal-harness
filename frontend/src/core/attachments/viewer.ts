/** The image `by` steps from `at` among `count` images, wrapping around at either end. */
export function stepImage(at: number, count: number, by: 1 | -1): number {
  return count > 0 ? (at + by + count) % count : 0
}

/** Where the shown image is among the message's images: "2 of 3". */
export function positionText(at: number, count: number): string {
  return `${at + 1} of ${count}`
}
