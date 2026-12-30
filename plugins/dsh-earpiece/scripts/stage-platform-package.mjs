import { chmod, copyFile, mkdir, readFile, writeFile } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

const { values: { platform, arch, bin, out } } = parseArgs({
  options: {
    platform: { type: 'string' }, arch: { type: 'string' },
    bin: { type: 'string' }, out: { type: 'string' },
  },
})
if (!platform || !arch || !bin || !out || !/^[a-z0-9]+$/.test(platform) || !/^[a-z0-9]+$/.test(arch)) {
  throw new Error('Usage: node scripts/stage-platform-package.mjs --platform darwin --arch arm64 --bin <file> --out <directory>')
}
const base = JSON.parse(await readFile(new URL('../package.json', import.meta.url), 'utf8'))
const name = base.name + '-' + platform + '-' + arch
const executable = platform === 'darwin' ? 'aearctl' : platform === 'win32' ? 'earpiece-daemon.exe' : 'earpiece-daemon'
const root = resolve(out)
const dest = join(root, 'bin', executable)
await mkdir(join(root, 'bin'), { recursive: true })
await copyFile(bin, dest)
await chmod(dest, 0o755)
await writeFile(join(root, 'package.json'), JSON.stringify({
  name, version: base.version, description: 'Earpiece daemon for ' + platform + '-' + arch,
  os: [platform], cpu: [arch], files: ['bin'], publishConfig: base.publishConfig,
  repository: base.repository, license: base.license,
}, null, 2) + '\n')
console.log(name, root)
