import test from 'node:test'
import assert from 'node:assert/strict'
import { registerHooks } from 'node:module'
import { TABS, globalFieldSpecs } from '../components/settings/spec.ts'
import { ApiError, createApi } from '../protocol/api.ts'
import { getPath, KNOWN_TOP_KEYS, preserveUnmanaged } from '../components/settings/cfgpath.ts'

// Match toolGroups.test.mjs: resolve production bundler-style imports to
// their source files while loading real modules under Node's TS runner.
const sourceImports = registerHooks({
  resolve(specifier, context, nextResolve) {
    try {
      return nextResolve(specifier, context)
    } catch (error) {
      if (
        error.code !== 'ERR_MODULE_NOT_FOUND' ||
        !specifier.startsWith('.') ||
        /\.[a-z]+$/i.test(specifier)
      )
        throw error
      return nextResolve(`${specifier}.ts`, context)
    }
  },
})
let fillValue, collectValue, collectFields
try {
  ;({ fillValue, collectValue, collectFields } = await import('../components/settings/convert.ts'))
} finally {
  sourceImports.deregister()
}

const specs = globalFieldSpecs()
const webSearchSpec = specs.find((spec) => spec.key === 'web_search.enabled')
const permissionSpecs = TABS.find(({ id }) => id === 'permission').sections.flatMap(
  ([, fields]) => fields,
)

test('permission settings offer only safe defaults and keep all sandbox network controls', () => {
  const mode = permissionSpecs.find(({ key }) => key === 'approval.mode')
  const values = mode.options.map(([value]) => value)
  assert.deepEqual(values, ['request-approval', 'auto-review'])
  assert.equal(fillValue(mode, undefined), 'request-approval')
  for (const value of values) {
    const config = {}
    collectValue(mode, fillValue(mode, value), config)
    assert.deepEqual(config, { approval: { mode: value } })
  }
  const invalid = {}
  collectValue(mode, 'full-access', invalid)
  assert.deepEqual(invalid, {})
  assert.deepEqual(
    permissionSpecs.map(({ key }) => key),
    [
      'approval.mode',
      'approval.review_model',
      'sandbox.require_isolation',
      'sandbox.network',
      'sandbox.proxy.unmatched',
      'sandbox.proxy.deny_private',
    ],
  )
})

test('saving and clearing isolation and a review model preserves sandbox network settings', () => {
  const original = {
    approval: { mode: 'auto-review', review_model: ' provider/model ' },
    sandbox: {
      require_isolation: true,
      network: 'proxy',
      proxy: { unmatched: 'deny', deny_private: false },
    },
    rules: { enabled: true },
    future_section: { keep: true },
  }
  const states = Object.fromEntries(
    permissionSpecs.map((spec) => [spec.key, fillValue(spec, getPath(original, spec.key))]),
  )
  const collected = {}
  collectFields(permissionSpecs, states, collected)
  preserveUnmanaged(collected, original)
  assert.deepEqual(collected, {
    approval: { mode: 'auto-review', review_model: 'provider/model' },
    sandbox: original.sandbox,
    future_section: original.future_section,
  })

  const resetIsolation = {}
  collectFields(
    permissionSpecs,
    { ...states, 'approval.review_model': '', 'sandbox.require_isolation': false },
    resetIsolation,
  )
  preserveUnmanaged(resetIsolation, collected)
  assert.deepEqual(resetIsolation, {
    approval: { mode: 'auto-review' },
    sandbox: { network: 'proxy', proxy: { unmatched: 'deny', deny_private: false } },
    future_section: original.future_section,
  })

  const resetNetwork = {}
  collectFields(permissionSpecs, { 'approval.mode': 'request-approval' }, resetNetwork)
  preserveUnmanaged(resetNetwork, resetIsolation)
  assert.ok(
    !Object.hasOwn(resetNetwork, 'sandbox'),
    'cleared network overrides must not be restored',
  )
})

test('approval mode API uses the session route and confirms only full access', async (t) => {
  const baseline = { mode: 'request-approval', full_access_allowed: true }
  const fetch = t.mock.method(globalThis, 'fetch', async (_path, { body }) => {
    const request = body && JSON.parse(body)
    return Response.json(request ? { ...baseline, mode: request.mode } : baseline)
  })
  const api = createApi({
    getToken: () => 'test',
    onUnauthorized: () => assert.fail('unexpected 401'),
  })
  const path = '/v1/sessions/session%2Fid/approval-mode'
  assert.deepEqual(await api.getSessionApprovalMode('session/id'), baseline)
  await api.setSessionApprovalMode('session/id', 'auto-review', true)
  await api.setSessionApprovalMode('session/id', 'full-access', true)
  assert.deepEqual(
    fetch.mock.calls.map(({ arguments: [url, request] }) => [
      url,
      request.method,
      request.body && JSON.parse(request.body),
    ]),
    [
      [path, 'GET', undefined],
      [path, 'POST', { mode: 'auto-review' }],
      [path, 'POST', { mode: 'full-access', confirm_full_access: true }],
    ],
  )
  assert.equal(fetch.mock.calls[0].arguments[1].headers['Cache-Control'], 'no-cache')
  fetch.mock.mockImplementationOnce(async () =>
    Response.json({ error: { code: 'denied', message: 'Isolation is required' } }, { status: 403 }),
  )
  await assert.rejects(
    api.setSessionApprovalMode('session/id', 'full-access', true),
    (error) =>
      error instanceof ApiError &&
      error.status === 403 &&
      error.message === 'Isolation is required',
  )
  fetch.mock.mockImplementationOnce(async () => Response.json({ mode: 'full-access' }))
  await assert.rejects(
    api.getSessionApprovalMode('session/id'),
    /Invalid session permissions response/,
  )
})

test('human approval POST binds the decision to the displayed call without a standing rule', async (t) => {
  const result = { resolved: true }
  const fetch = t.mock.method(globalThis, 'fetch', async () => Response.json(result))
  const api = createApi({
    getToken: () => 'test',
    onUnauthorized: () => assert.fail('unexpected 401'),
  })
  assert.deepEqual(
    await api.resolveApproval('session', 'approval', {
      callId: 'call',
      argsHash: 'hash',
      decision: 'deny',
    }),
    result,
  )
  const [path, request] = fetch.mock.calls[0].arguments
  assert.equal(path, '/v1/sessions/session/approvals/approval')
  assert.equal(request.method, 'POST')
  assert.deepEqual(JSON.parse(request.body), {
    call_id: 'call',
    args_hash: 'hash',
    decision: 'deny',
    client: 'web',
  })
})

test('web search spec is a top-level optional tristate defaulting to 关', () => {
  assert.ok(webSearchSpec)
  assert.equal(webSearchSpec.type, 'tristate')
  assert.equal(webSearchSpec.def, '关')
  assert.ok(!webSearchSpec.required)
  assert.match(`${webSearchSpec.label} ${webSearchSpec.hint}`, /重启/)
  assert.ok(KNOWN_TOP_KEYS.has('web_search'))
})

for (const [name, value, state] of [
  ['absent', undefined, ''],
  ['false', false, 'false'],
  ['true', true, 'true'],
]) {
  test(`web search ${name}: actual spec fill, collection and JSON round trips`, () => {
    assert.ok(webSearchSpec)
    const config = value === undefined ? {} : { web_search: { enabled: value } }
    const loaded = JSON.parse(JSON.stringify(config))
    assert.equal(fillValue(webSearchSpec, getPath(loaded, webSearchSpec.key)), state)
    const collected = {}
    collectValue(webSearchSpec, state, collected)
    assert.deepEqual(collected, config)
    assert.equal(getPath(collected, 'tools.web_search.enabled'), undefined)
    const serialized = JSON.parse(JSON.stringify(collected))
    assert.deepEqual(serialized, config)
    assert.equal(fillValue(webSearchSpec, getPath(serialized, webSearchSpec.key)), state)
    const recollected = {}
    collectFields([webSearchSpec], { [webSearchSpec.key]: state }, recollected)
    preserveUnmanaged(recollected, loaded)
    assert.deepEqual(JSON.parse(JSON.stringify(recollected)), config)
    if (value === undefined) {
      assert.ok(!Object.hasOwn(collected, 'web_search'), 'Default off must omit the override')
    } else {
      assert.equal(typeof serialized.web_search.enabled, 'boolean')
    }
  })
}

for (const enabled of [false, true]) {
  test(`reset web search ${enabled} to default does not preserve the old override`, () => {
    const original = {
      web_search: { enabled },
      future_section: { keep: true },
      ui: { keymap: 'vim' },
    }
    const before = JSON.stringify(original)
    const reset = {}
    collectFields(specs, { 'web_search.enabled': '' }, reset)
    preserveUnmanaged(reset, original)
    assert.ok(!Object.hasOwn(reset, 'web_search'))
    assert.equal(getPath(reset, 'tools.web_search.enabled'), undefined)
    assert.deepEqual(reset.future_section, original.future_section)
    assert.equal(getPath(reset, 'ui.keymap'), 'vim')
    assert.equal(JSON.stringify(original), before, 'Preservation must not mutate the baseline')
    const serialized = JSON.parse(JSON.stringify(reset))
    assert.ok(!Object.hasOwn(serialized, 'web_search'))
    assert.equal(fillValue(webSearchSpec, getPath(serialized, webSearchSpec.key)), '')
  })
}
