/**
 * A deliberately broken controller: it tracks modes like the real one but
 * never corrects the position. Only the test that proves the scroll checks
 * can fail uses it.
 */
import { createScrollController, type ScrollController } from '../../core/scroll/controller'

export function createBrokenController(): ScrollController {
  const real = createScrollController()
  return { ...real, settle: () => null }
}
