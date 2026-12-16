import assert from 'node:assert/strict'
import test from 'node:test'
import { createSearchAPI } from 'fumadocs-core/search/server'
import { optionSearch } from '../app/option-search.ts'

const guide = { title: 'Build system', url: '/docs/user/build-system/',
  content: 'Use test --report output.json and --watch to repeat.' }
const other = { title: 'Reports', url: '/docs/contributor/compatibility/', content: 'test --report' }
const notes = Array.from({ length: 12 }, (_, i) => ({
  title: 'Test report', url: '/docs/adr/' + i + '/', content: 'Test report from the next build',
}))

async function results(query, indexes, search = optionSearch(query)) {
  const api = createSearchAPI('simple', { indexes, search })
  return (await api.search(query)).map(hit => hit.url)
}

test('a guide with the option survives the search result limit', async () => {
  const indexes = [...notes, other, guide]
  const query = 'test --report'
  const hits = await results(query, indexes)
  assert.deepEqual(hits.slice(0, 2), [guide.url, other.url])
})

test('match whole options, including several in one query', async () => {
  const partial = { title: 'Watch reports', url: '/docs/user/other/',
    content: 'test --watch --report-format' }
  const indexes = [partial, other, guide]
  for (const query of ['--REPORT', '--report=log.json', 'test --watch --report', 'test --report --watch'])
    assert.equal((await results(query, indexes))[0], guide.url)
})

test('filenames with double hyphens do not add options', async () => {
  for (const query of ['test --report test--output.json', 'test --report=ci--tests.json'])
    assert.equal((await results(query, [...notes, guide]))[0], guide.url)
  for (const word of ['test--report', 'logs/--report', '--report_file'])
    assert.equal(optionSearch(word), undefined)
})

test('ordinary words and unknown options keep the standard ranking', async () => {
  const indexes = [...notes, other, guide]
  for (const query of ['watch', 'test --', 'ADR-0001', 'test --unknown'])
    assert.deepEqual(await results(query, indexes), await results(query, indexes, {}))
})
