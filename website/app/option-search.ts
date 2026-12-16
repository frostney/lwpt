import type { StaticOptions } from 'fumadocs-core/search/client'

function options(text: string) {
  const flags = new Set<string>()
  // Docs join options with slashes. Skip paths and file extensions in
  // pasted arguments, while allowing a period at the end of a sentence.
  for (const [, group] of text.matchAll(/(?:^|[\s([{"'`,|])(--[\w./-]+)/g)) {
    for (const token of group.split('/')) {
      const flag = /^(--[a-z][a-z0-9-]*)\.?$/i.exec(token)?.[1]
      if (!flag) break
      flags.add(flag.toLowerCase())
    }
  }
  return flags
}

// Full-text search drops the dashes, so ordinary words like "from" can
// displace every example of --from before the result limit is applied.
export function optionSearch(query: string): StaticOptions['search'] {
  const wanted = [...options(query)]
  if (!wanted.length) return

  const ranks = new Map<string, number>()
  function rank(page: Record<string, unknown>) {
    if (typeof page.url !== 'string' || typeof page.content !== 'string') return 0
    const cached = ranks.get(page.url)
    if (cached !== undefined) return cached
    const flags = options(page.content)
    const matches = wanted.every(flag => flags.has(flag))
    const priority = matches ? (page.url.startsWith('/docs/user/') ? 2 : 1) : 0
    ranks.set(page.url, priority)
    return priority
  }

  return {
    sortBy: ([idA, scoreA, a], [idB, scoreB, b]) =>
      rank(b) - rank(a) || scoreB - scoreA || idA - idB,
  }
}
