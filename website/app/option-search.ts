import type { useStaticSearch } from 'fumadocs-core/search/client'

type SearchOptions = NonNullable<Parameters<typeof useStaticSearch>[0]>['search']

function options(text: string) {
  return new Set(text.match(/--[a-z][a-z0-9-]*/gi)?.map(flag => flag.toLowerCase()))
}

// Full-text search drops the dashes, so ordinary words like "from" can
// displace every example of --from before the result limit is applied.
export function optionSearch(query: string): SearchOptions {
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
