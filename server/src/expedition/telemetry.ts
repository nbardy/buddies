import fs from 'node:fs';
import path from 'node:path';
import type { Beat } from './types';

// Heartbeats are per-step files, never log entries: the log stays decision-only and `view` never
// reads them (I2). Zero Buddies imports: the CLI's `status` reads these directly.

export const beatPath = (folder: string, sid: string) =>
  path.join(folder, 'work', sid, 'beat.json');

// At most one write per 2 s, except a phase change, which is written at once. tmp + rename, so a
// reader never sees a torn file.
export function createBeatWriter(folder: string, sid: string): (b: Beat) => void {
  const file = beatPath(folder, sid);
  let last: Beat | undefined;
  return (b) => {
    if (last && last.phase === b.phase && b.at - last.at < 2000) return;
    last = b;
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const tmp = `${file}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(b));
    fs.renameSync(tmp, file);
  };
}

// A beat is advisory: a missing or unreadable file reads as "no telemetry", never an error.
export function readBeat(folder: string, sid: string): Beat | undefined {
  try {
    return JSON.parse(fs.readFileSync(beatPath(folder, sid), 'utf8')) as Beat;
  } catch {
    return undefined;
  }
}

export function readAllBeats(folder: string): Map<string, Beat> {
  const beats = new Map<string, Beat>();
  const work = path.join(folder, 'work');
  if (!fs.existsSync(work)) return beats;
  for (const sid of fs.readdirSync(work)) {
    const beat = readBeat(folder, sid);
    if (beat) beats.set(sid, beat);
  }
  return beats;
}
