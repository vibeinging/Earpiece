import { statSync } from 'node:fs'
import { homedir } from 'node:os'
import { posix, win32 } from 'node:path'

export function resolveEarpiecePaths(
  configDataDir?: string,
  env: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform = process.platform,
  homeDir = homedir(),
) {
  const path = platform === 'win32' ? win32 : posix
  const custom = configDataDir?.trim() || env.EARPIECE_DATA_DIR?.trim()
  const database = (dir: string) => path.join(dir, 'earpiece.sqlite3')
  const installed = (dir: string) => statSync(database(dir), { throwIfNoEntry: false })?.isFile() === true
  let dataDir: string
  if (custom) {
    dataDir = path.resolve(custom.replace(/^~(?=[/\\]|$)/, () => homeDir))
  } else if (platform === 'darwin') {
    const root = path.join(homeDir, 'Library', 'Application Support')
    dataDir = path.join(root, 'Earpiece')
    const legacy = path.join(root, 'A-ear')
    if (!installed(dataDir) && installed(legacy)) dataDir = legacy
  } else if (platform === 'win32') {
    dataDir = path.join(env.APPDATA?.trim() || path.join(homeDir, 'AppData', 'Roaming'), 'Earpiece')
  } else {
    dataDir = path.join(homeDir, '.local', 'share', 'Earpiece')
  }
  return {
    dataDir, dbPath: database(dataDir), liveJsonPath: path.join(dataDir, 'live.json'),
    transcriptsDir: path.join(dataDir, 'transcripts'), exists: installed(dataDir),
  }
}
