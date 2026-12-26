// Turns a script into a silent scrolling video, so iOS can float it over other apps.
// A live page can freeze in the background; a finished video file does not depend on it.
const FPS = 30, W = 960, H = 540, LEAD = 10; // LEAD: seconds to get to the camera and press record

const enc = s => [...s].map(c => c.charCodeAt(0));
const u16 = (...n) => n.flatMap(v => [v >>> 8 & 255, v & 255]);
const u32 = (...n) => n.flatMap(v => [v >>> 24 & 255, v >>> 16 & 255, v >>> 8 & 255, v & 255]);
const box = (type, ...parts) => { const b = parts.flat(); return u32(b.length + 8).concat(enc(type), b); };
const zeros = n => Array(n).fill(0);
const matrix = u32(65536, 0, 0, 0, 65536, 0, 0, 0, 1073741824);

// Minimal MP4: one H.264 track, constant frame rate, frames in display order.
export function mp4(frames, avcC) {
  const n = frames.length;
  const ftyp = box('ftyp', enc('isom'), u32(512), enc('isomiso2avc1mp41'));
  const moov = at => box('moov',
    box('mvhd', u32(0, 0, 0, FPS, n, 65536), u16(256), zeros(10), matrix, zeros(24), u32(2)),
    box('trak',
      box('tkhd', u32(3, 0, 0, 1, 0, n), zeros(16), matrix, u32(W * 65536, H * 65536)),
      box('mdia',
        box('mdhd', u32(0, 0, 0, FPS, n), u16(0x55c4, 0)),
        box('hdlr', u32(0, 0), enc('vide'), zeros(12), enc('Video'), [0]),
        box('minf',
          box('vmhd', u32(1), zeros(8)),
          box('dinf', box('dref', u32(0, 1), box('url ', u32(1)))),
          box('stbl',
            box('stsd', u32(0, 1), box('avc1', zeros(6), u16(1), zeros(16), u16(W, H), u32(0x480000, 0x480000, 0), u16(1), zeros(32), u16(24, 65535), box('avcC', [...avcC]))),
            box('stts', u32(0, 1, n, 1)),
            box('stss', u32(0, frames.filter(f => f.key).length), frames.flatMap((f, i) => f.key ? u32(i + 1) : [])),
            box('stsc', u32(0, 1, 1, n, 1)),
            box('stsz', u32(0, 0, n), frames.flatMap(f => u32(f.data.length))),
            box('stco', u32(0, 1, at)))))));
  const at = ftyp.length + moov(0).length + 8;
  const size = frames.reduce((s, f) => s + f.data.length, 8);
  return new Blob([new Uint8Array([...ftyp, ...moov(at), ...u32(size), ...enc('mdat')]), ...frames.map(f => f.data)], { type: 'video/mp4' });
}

function wrap(ctx, script, width) {
  const lines = [];
  for (const para of script.trim().split('\n')) {
    let line = '';
    for (const word of para.split(/\s+/).filter(Boolean)) {
      const next = line ? line + ' ' + word : word;
      if (line && ctx.measureText(next).width > width) { lines.push(line); line = word; } else line = next;
    }
    lines.push(line);
  }
  return lines;
}

export async function scriptVideo({ script, wpm, size, mirror }, onProgress, cancelled) {
  const canvas = Object.assign(document.createElement('canvas'), { width: W, height: H });
  const ctx = canvas.getContext('2d', { alpha: false });
  const px = size * 2.2, lh = px * 1.3; // the floating window shows this at roughly 40% scale
  const font = `600 ${px}px -apple-system, system-ui, sans-serif`;
  ctx.font = font;
  const lines = wrap(ctx, script, W - 60);
  const reading = script.trim().split(/\s+/).length / wpm * 60;
  const total = Math.ceil((LEAD + reading + 3) * FPS), speed = lines.length * lh / reading;

  const frames = []; let avcC, failed;
  const encoder = new VideoEncoder({
    output(chunk, meta) {
      if (meta?.decoderConfig?.description) { const d = meta.decoderConfig.description; avcC = ArrayBuffer.isView(d) ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength) : new Uint8Array(d); }
      const data = new Uint8Array(chunk.byteLength); chunk.copyTo(data);
      frames.push({ data, key: chunk.type === 'key' });
    },
    error(e) { failed = e; }
  });
  try {
    encoder.configure({ codec: 'avc1.42001f', width: W, height: H, bitrate: 2e6, framerate: FPS, latencyMode: 'realtime', avc: { format: 'avc' } });
    for (let i = 0; i < total; i++) {
      if (failed) throw failed;
      if (cancelled()) return null;
      const t = i / FPS, y = Math.min(Math.max(0, t - LEAD) * speed, (lines.length - 1) * lh);
      ctx.setTransform(1, 0, 0, 1, 0, 0); ctx.fillStyle = '#000'; ctx.fillRect(0, 0, W, H);
      if (mirror) ctx.setTransform(-1, 0, 0, 1, W, 0);
      ctx.font = font; ctx.textAlign = 'center'; ctx.textBaseline = 'top'; ctx.fillStyle = '#f5f3ec';
      for (let l = Math.max(0, Math.floor(y / lh)); l < lines.length && l * lh - y < H; l++) ctx.fillText(lines[l], W / 2, 16 + l * lh - y);
      if (t < LEAD) {
        ctx.fillStyle = '#ffc53d'; ctx.fillRect(0, H - 92, W, 92);
        ctx.fillStyle = '#1b1500'; ctx.font = '600 52px -apple-system, system-ui, sans-serif'; ctx.fillText(`Starts in ${Math.ceil(LEAD - t)}`, W / 2, H - 74);
      }
      const frame = new VideoFrame(canvas, { timestamp: Math.round(i * 1e6 / FPS), duration: Math.round(1e6 / FPS) });
      encoder.encode(frame, { keyFrame: i % 60 === 0 }); frame.close();
      while (encoder.encodeQueueSize > 8 && !failed) await new Promise(r => setTimeout(r, 4));
      if (i % 30 === 0) { onProgress(i / total); await new Promise(r => setTimeout(r)); }
    }
    await encoder.flush();
    if (failed) throw failed;
    if (frames.length !== total || !avcC) throw new Error('some frames were dropped');
    return mp4(frames, avcC);
  } finally { if (encoder.state !== 'closed') encoder.close(); }
}
