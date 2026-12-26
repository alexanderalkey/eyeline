export const norm = w => w.toLowerCase().normalize('NFD').replace(/[^\p{L}\p{N}]/gu, '');

// Given script words, the next expected index, and the words heard so far,
// return the new next index. Never moves back; stays put when off script.
export function follow(script, pos, heard) {
  let best = pos, bestRun = 0;
  for (let i = pos; i < Math.min(script.length, pos + 40); i++) {
    let run = 0;
    while (run < 4 && i - run >= 0 && run < heard.length && script[i - run] === heard[heard.length - 1 - run]) run++;
    const ahead = i - pos;
    const needed = ahead <= 1 ? 1 : ahead <= 12 ? 2 : 3; // a bigger jump needs more proof
    if (run >= needed && run > bestRun) { best = i + 1; bestRun = run; }
  }
  return best;
}

// Tells speech from room noise by tracking the room's quiet level.
export function voiceDetector() {
  let floor = 0.01, last = -Infinity;
  return (rms, now, dt, factor) => {
    floor += (rms - floor) * Math.min(1, dt / (rms < floor ? 0.2 : 20));
    if (rms > Math.max(0.004, floor * factor)) last = now;
    return now - last < 0.5; // bridge the gaps between words
  };
}
