import type { StaticOptions } from 'fumadocs-core/search/client'

function options(text: string) {
  const flags = new Set<string>()
  // A slash can join documented options or start a file path. Only
  // accept a group when every part is an option, allowing a final period.
  for (const [, group] of text.matchAll(/(?:^|[\s([{"'`,|])(--[^\s=,;:!?)}\]"'`|]+)/g)) {
    const names = group.toLowerCase().replace(/\.$/, '').split('/')
    if (names.every(name => /^--[a-z][a-z0-9-]*$/.test(name))) {
      for (const name of names) flags.add(name)
    }
  }
  return flags
}

// Full-text search drops the dashes, so ordinary words like "from" can
// displace every example of --from before the result limit is applied.
export function optionSearch(query: string): StaticOptions['search'] {
  // Quoted values and paths with spaces can themselves contain "--words".
  // Keep a standalone quoted option searchable. Full-text search still
  // receives the original query.
  const terms = query.replace(/(^|[\s=])("(?:[^"\\]|\\.)*"|'[^']*')/g,
    (match, separator, quoted) => separator === '=' || /\s/.test(quoted) ? ' ' : match)
  const wanted = [...options(terms)]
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
