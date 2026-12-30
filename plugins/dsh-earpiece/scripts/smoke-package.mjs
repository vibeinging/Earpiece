import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { test } from 'node:test'
import { runInNewContext } from 'node:vm'

const root = new URL('../', import.meta.url)
const name = '@vibeinging/dsh-earpiece'
const browserImports = new Set(['react', 'react/jsx-runtime'])
const required = [
  'package.json', 'cordis.patch.yml', 'README.md', 'README.en.md', 'LICENSE',
  'lib/index.js', 'lib/client.js', 'lib/client.js.map',
  'lib/types/index.d.ts', 'lib/types/types.d.ts', 'lib/types/earpiece-db.d.ts', 'lib/types/paths.d.ts',
  'lib/types/client/index.d.ts', 'lib/types/client/locales.d.ts',
]

function read(path) {
  const text = readFileSync(new URL(path, root), 'utf8')
  assert.ok(text.trim(), `Empty file: ${path}`)
  return text
}

function checkClient(code) {
  assert.match(code, /window\.__ModuleLoader__\.load\s*\(/u)
  assert.ok(code.includes(name), 'Missing Earpiece module ID')
  assert.doesNotMatch(code, /\b(?:from|import)\s*['"]@deepseek-ai\//u, 'Runtime SDK dependency in client bundle')
  for (const [, , id] of code.matchAll(/\b(?:require|import)\s*\(\s*(?:(['"`])([^'"`]+)\1\s*\))?/gu)) {
    assert.ok(id, 'Expected a literal browser import')
    assert.ok(!id.startsWith('@deepseek-ai/'), 'Runtime SDK dependency in client bundle')
    assert.ok(browserImports.has(id), `Unexpected browser import: ${id}`)
  }
}

function checkFiles(files) {
  const paths = new Set(files.map(file => file.path))
  for (const path of required) assert.ok(paths.has(path), `npm pack is missing ${path}`)
  for (const path of paths) {
    if (required.includes(path)) continue
    assert.match(path, /^lib\/types\/.+\.d\.ts$/u, `Unexpected package file: ${path}`)
  }
}

test('package entry points and Cordis registration', () => {
  const pkg = JSON.parse(read('package.json'))
  assert.equal(pkg.name, name)
  assert.ok(!pkg.private)
  assert.equal(pkg.license, 'MIT')
  assert.equal(pkg.main, 'lib/index.js')
  assert.equal(pkg.types, 'lib/types/index.d.ts')
  assert.equal(pkg.exports['.'].default, './lib/index.js')
  assert.equal(pkg.exports['.'].types, './lib/types/index.d.ts')
  assert.equal(pkg.exports['./client'].default, './lib/client.js')
  assert.equal(pkg.exports['./client'].types, './lib/types/client/index.d.ts')
  assert.equal(pkg.dsh.client.platform, 'web')
  assert.equal(pkg.dsh.bundle.patch, './cordis.patch.yml')
  assert.equal(pkg.exports['./cordis.patch.yml'], pkg.dsh.bundle.patch)
  const patch = read('cordis.patch.yml')
  assert.match(patch, /^\s*-\s+insert:\s*$/mu)
  assert.match(patch, /^\s*-\s+id:\s+earpiece\s*$/mu)
  assert.match(patch, /^\s*name:\s+['"]?@vibeinging\/dsh-earpiece['"]?\s*$/mu)
})

test('built Host and declarations', () => {
  const host = read('lib/index.js')
  for (const feature of ['recorder/control', 'earpiece_save_summary', 'getChunkAudioPath', 'aearctl', '--data-dir', 'todo_toggle', 'todo_add', 'todo_delete']) {
    assert.ok(host.includes(feature), `Host build is missing ${feature}`)
  }
  // A tool such as earpiece_search alone does not expose a browser RPC.
  const routes = host.match(/\[([^[\]]*["']todos\/toggle["'][^[\]]*)\]\.includes\(method\)/u)
  assert.ok(routes, 'Missing HTTP RPC allowlist')
  const methods = routes[1].split(',').map(route => route.trim().slice(1, -1))
  for (const method of ['search', 'todos/add', 'todos/delete', 'todos/toggle', 'summaries/save']) {
    assert.ok(methods.includes(method), `Missing HTTP route: ${method}`)
    assert.match(host, new RegExp(`case\\s+["']${method}["']\\s*:`, 'u'), `Missing Host RPC: ${method}`)
  }
  assert.match(read('lib/types/index.d.ts'), /daemonBin\?\s*:\s*string/u)
  const types = read('lib/types/types.d.ts')
  assert.match(types, /chunkId: number/u)
  assert.match(types, /offsetMs: number/u)
  assert.match(types, /recorder: EarpieceRecorderStatus/u)
  read('lib/types/client/index.d.ts')
})

test('browser bundle uses the DSH loader without runtime SDK imports', () => {
  checkClient(read('lib/client.js'))
})

test('built browser module registers only the left panel, main and embedded chat', () => {
  const require = createRequire(import.meta.url)
  const slots = new Map()
  const chat = 'earpiece.chat.conversation'
  function load({ id, factory }) {
    assert.equal(id, name)
    const client = factory(moduleId => {
      assert.ok(browserImports.has(moduleId), `Unexpected browser import: ${moduleId}`)
      return require(moduleId)
    })
    client.apply({
      effect(register) { register() },
      get(key) {
        assert.notEqual(key, 'sidebarRightTabs')
      },
      locale: { register() {}, bind: ns => key => ns + '.' + key },
      slots: {
        inject(slot, register) {
          register()
          assert.ok(slots.has(slot), `Missing registration for ${slot}`)
        },
        register(options, render) {
          const { name, locale } = options
          assert.equal(typeof render, 'function')
          assert.ok(!slots.has(name), `Duplicate registration for ${name}`)
          assert.equal(locale, 'earpiece')
          slots.set(name, options)
        },
      },
    })
  }
  runInNewContext(read('lib/client.js'), { window: { __ModuleLoader__: { load } } })
  assert.deepEqual(new Set(slots.keys()), new Set(['sidebar.panellist', 'main', chat]))
  const panel = slots.get('sidebar.panellist')
  assert.equal(panel?.id, 'earpiece')
  assert.equal(panel.order, 15)
  assert.equal(panel.label(), 'earpiece.title')
  const main = slots.get('main')
  assert.equal(main.key, panel.id)
  assert.deepEqual(Object.keys(main.children), [chat])
  assert.equal(main.children[chat].kind, 'single')
  assert.equal(main.children[chat].scope, 'session')
})

test('npm pack includes all public entry points and only distribution files', () => {
  // Windows installs npm as a .cmd shim. All arguments here are fixed literals.
  const output = execFileSync('npm', ['pack', '--dry-run', '--json', '--ignore-scripts'], {
    cwd: root, encoding: 'utf8', shell: process.platform === 'win32',
  })
  const packages = JSON.parse(output)
  assert.equal(packages.length, 1)
  assert.equal(packages[0].name, name)
  checkFiles(packages[0].files)
})

test('client guard accepts React and rejects missing loaders and runtime SDK calls', () => {
  const bundle = body => `window.__ModuleLoader__.load({ id: "${name}", factory: (require) => { ${body} } })`
  checkClient(bundle('require("react/jsx-runtime")'))
  assert.throws(() => checkClient(bundle('import(moduleId)')), /literal browser import/u)
  assert.throws(() => checkClient(bundle('import("other-library")')), /Unexpected browser import/u)
  assert.throws(() => checkClient(`/* ${name} */`), /__ModuleLoader__/u)
  for (const call of [
    "import '@deepseek-ai/dsh-tools'", "import sdk from '@deepseek-ai/cordis'",
    "require('@deepseek-ai/dsh-tools')", 'require ( "@deepseek-ai/cordis")', 'import("@deepseek-ai/dsh-tools")',
  ]) {
    assert.throws(() => checkClient(bundle(call)), /Runtime SDK dependency/u)
  }
})

test('pack guard allows nested declarations but rejects missing or unrelated files', () => {
  const files = required.map(path => ({ path }))
  checkFiles([...files, { path: 'lib/types/client/EarpieceWorkbench.d.ts' }])
  for (const path of required) {
    assert.throws(() => checkFiles(files.filter(file => file.path !== path)), /npm pack is missing/u)
  }
  for (const path of ['live.json', 'earpiece.sqlite3', 'lib/earpiece-daemon.exe', 'recordings/test.wav']) {
    assert.throws(() => checkFiles([...files, { path }]), /Unexpected package file/u)
  }
})
