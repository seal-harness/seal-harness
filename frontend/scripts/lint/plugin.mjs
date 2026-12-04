/**
 * Rules oxlint has no built-in for, as an oxlint JS plugin.
 *
 * no-fixed-wait: a test must wait for a condition or move simulated time,
 * never sleep for a fixed time. Flags `page.waitForTimeout(…)` and a
 * `setTimeout(fn, ms)` whose delay is anything but a literal 0. A bare
 * `setTimeout(fn)` / `setTimeout(fn, 0)` only lets pending promises run,
 * which is not a wait; under `vi.useFakeTimers()` it is simulated anyway.
 */
const timerHosts = new Set(['window', 'globalThis', 'self'])

function isSetTimeout(callee) {
  if (callee.type === 'Identifier') return callee.name === 'setTimeout'
  return callee.type === 'MemberExpression' && !callee.computed &&
    callee.object.type === 'Identifier' && timerHosts.has(callee.object.name) &&
    callee.property.type === 'Identifier' && callee.property.name === 'setTimeout'
}

const isZero = (node) => node.type === 'Literal' && node.value === 0

const noFixedWait = {
  meta: {
    type: 'problem',
    docs: { description: 'No fixed waits in tests.' },
    messages: {
      sleep: 'No fixed waits in tests: wait for a condition, or move simulated time (vi.useFakeTimers).',
    },
    schema: [],
  },
  create(context) {
    return {
      CallExpression(node) {
        const callee = node.callee
        const waitForTimeout = callee.type === 'MemberExpression' && !callee.computed &&
          callee.property.type === 'Identifier' && callee.property.name === 'waitForTimeout'
        const sleeps = isSetTimeout(callee) && node.arguments.length > 1 && !isZero(node.arguments[1])
        if (waitForTimeout || sleeps) context.report({ node, messageId: 'sleep' })
      },
    }
  },
}

export default {
  meta: { name: 'seal' },
  rules: { 'no-fixed-wait': noFixedWait },
}
