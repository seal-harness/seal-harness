// The core cannot read the page at all: `location` is a banned global, so the
// screenshot machine's Page row can only come from the platform's pageFacts.
export const where = () => location.pathname // expect: no-restricted-globals
