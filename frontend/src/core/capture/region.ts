/** Points and rectangles in one coordinate space. */
export type Point = { x: number; y: number }
export type Size = { width: number; height: number }
export type Rect = { x: number; y: number; width: number; height: number }
/** An element's box on screen: its origin is needed to translate a pointer into it. */
export type Box = { left: number; top: number; width: number; height: number }

const clamp = (v: number, lo: number, hi: number) => Math.min(Math.max(v, lo), hi)

/**
 * The rectangle between two dragged points, in the same coordinate space,
 * clamped to `bounds`. `null` when either side is shorter than `min` (a press
 * that never moved, or a drag too small to be a selection).
 */
export function dragRect(a: Point, b: Point, bounds: Size, min = 3): Rect | null {
  const x1 = clamp(Math.min(a.x, b.x), 0, bounds.width)
  const x2 = clamp(Math.max(a.x, b.x), 0, bounds.width)
  const y1 = clamp(Math.min(a.y, b.y), 0, bounds.height)
  const y2 = clamp(Math.max(a.y, b.y), 0, bounds.height)
  const width = x2 - x1
  const height = y2 - y1
  if (width < min || height < min) return null
  return { x: x1, y: y1, width, height }
}

/**
 * A rectangle in the displayed image's box (CSS pixels) → the frame's own
 * pixels. The image is shown at its intrinsic aspect, so its border box *is*
 * the painted frame; the box's origin is not part of the rectangle already
 * (the caller subtracted it), and its size is what divides out.
 */
export function toFramePixels(rect: Rect, shown: Box, frame: Size): Rect {
  if (shown.width <= 0 || shown.height <= 0) return rect
  const sx = frame.width / shown.width
  const sy = frame.height / shown.height
  const x = Math.round(rect.x * sx)
  const y = Math.round(rect.y * sy)
  const width = clamp(Math.round(rect.width * sx), 1, frame.width)
  const height = clamp(Math.round(rect.height * sy), 1, frame.height)
  return { x: clamp(x, 0, frame.width - width), y: clamp(y, 0, frame.height - height), width, height }
}
