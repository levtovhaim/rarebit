// Rewrites an RGB or RGBA PNG as an 8-bit palette PNG (256 colours, median cut, no dithering), in place.
// The diagrams are flat colours and anti-aliased text, so 256 colours look the same and the file is a
// fraction of the size: draw.io's own PNG of the slide page is over the repository's 500 KB limit for an
// added file. Deterministic: the same input gives the same bytes. Node only, no packages.
// Usage: node png-palette.mjs <file.png>
import { readFileSync, writeFileSync } from "node:fs";
import { crc32, deflateSync, inflateSync } from "node:zlib";

const file = process.argv[2];
if (!file) {
  console.error("usage: node png-palette.mjs <file.png>");
  process.exit(2);
}
const buf = readFileSync(file);
if (buf.readUInt32BE(0) !== 0x89504e47) throw new Error(`${file}: not a PNG`);

// Read the chunks.
let width, height, depth, type, interlace;
const idat = [];
for (let off = 8; off < buf.length; ) {
  const len = buf.readUInt32BE(off);
  const name = buf.toString("latin1", off + 4, off + 8);
  const data = buf.subarray(off + 8, off + 8 + len);
  if (name === "IHDR") {
    width = data.readUInt32BE(0);
    height = data.readUInt32BE(4);
    [depth, type] = [data[8], data[9]];
    interlace = data[12];
  } else if (name === "IDAT") idat.push(data);
  off += 12 + len;
}
if (depth !== 8 || (type !== 2 && type !== 6) || interlace !== 0) {
  throw new Error(`${file}: expected an 8-bit, non-interlaced RGB or RGBA PNG (depth ${depth}, type ${type})`);
}

// Undo the row filters.
const bpp = type === 6 ? 4 : 3;
const stride = width * bpp;
const raw = inflateSync(Buffer.concat(idat));
const px = Buffer.alloc(stride * height);
for (let y = 0; y < height; y++) {
  const f = raw[y * (stride + 1)];
  const src = y * (stride + 1) + 1;
  const row = y * stride;
  for (let i = 0; i < stride; i++) {
    const a = i >= bpp ? px[row + i - bpp] : 0;
    const b = y > 0 ? px[row - stride + i] : 0;
    const c = i >= bpp && y > 0 ? px[row - stride + i - bpp] : 0;
    let v = raw[src + i];
    if (f === 1) v += a;
    else if (f === 2) v += b;
    else if (f === 3) v += (a + b) >> 1;
    else if (f === 4) {
      const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
      v += pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
    } else if (f !== 0) throw new Error(`${file}: unknown row filter ${f}`);
    px[row + i] = v & 255;
  }
}

// Composite any alpha onto white, and count the colours.
const n = width * height;
const rgb = new Uint32Array(n);
const counts = new Map();
for (let i = 0; i < n; i++) {
  let r = px[i * bpp], g = px[i * bpp + 1], b = px[i * bpp + 2];
  if (bpp === 4) {
    const al = px[i * 4 + 3] / 255;
    r = Math.round(r * al + 255 * (1 - al));
    g = Math.round(g * al + 255 * (1 - al));
    b = Math.round(b * al + 255 * (1 - al));
  }
  const k = (r << 16) | (g << 8) | b;
  rgb[i] = k;
  counts.set(k, (counts.get(k) || 0) + 1);
}

// Median cut over the distinct colours, weighted by how many pixels have each.
let colours = [...counts.keys()].sort((x, y) => x - y);
let palette;
if (colours.length <= 256) palette = colours.map((k) => [k >> 16, (k >> 8) & 255, k & 255]);
else {
  const ch = (k, c) => (k >> (16 - 8 * c)) & 255;
  let boxes = [colours];
  while (boxes.length < 256) {
    // Split the box with the widest channel range times its pixel count.
    let best = -1, bestScore = -1, bestCh = 0;
    boxes.forEach((box, bi) => {
      if (box.length < 2) return;
      let w = 0;
      for (const k of box) w += counts.get(k);
      for (let c = 0; c < 3; c++) {
        let lo = 255, hi = 0;
        for (const k of box) { const v = ch(k, c); if (v < lo) lo = v; if (v > hi) hi = v; }
        const score = (hi - lo) * w;
        if (score > bestScore) [best, bestScore, bestCh] = [bi, score, c];
      }
    });
    if (best < 0 || bestScore === 0) break;
    const box = boxes[best].slice().sort((x, y) => ch(x, bestCh) - ch(y, bestCh) || x - y);
    let total = 0;
    for (const k of box) total += counts.get(k);
    let acc = 0, cut = 1;
    for (let i = 0; i < box.length - 1; i++) {
      acc += counts.get(box[i]);
      if (acc >= total / 2) { cut = i + 1; break; }
      cut = i + 1;
    }
    boxes.splice(best, 1, box.slice(0, cut), box.slice(cut));
  }
  // Each box's colour: the most common colour in it, so flat fills and pure white stay exact.
  palette = boxes.map((box) => {
    let top = box[0];
    for (const k of box) if (counts.get(k) > counts.get(top)) top = k;
    return [top >> 16, (top >> 8) & 255, top & 255];
  });
}

// Map each colour to its nearest palette entry.
const nearest = new Map();
const index = (k) => {
  let i = nearest.get(k);
  if (i !== undefined) return i;
  const r = k >> 16, g = (k >> 8) & 255, b = k & 255;
  let bd = Infinity;
  palette.forEach(([pr, pg, pb], pi) => {
    const d = 2 * (r - pr) ** 2 + 4 * (g - pg) ** 2 + 3 * (b - pb) ** 2;
    if (d < bd) [bd, i] = [d, pi];
  });
  nearest.set(k, i);
  return i;
};
const out = Buffer.alloc((width + 1) * height);
for (let y = 0; y < height; y++) {
  out[y * (width + 1)] = 0;
  for (let x = 0; x < width; x++) out[y * (width + 1) + 1 + x] = index(rgb[y * width + x]);
}

// Write it: IHDR, PLTE, IDAT, IEND.
const chunk = (name, data) => {
  const head = Buffer.alloc(8);
  head.writeUInt32BE(data.length, 0);
  head.write(name, 4, "latin1");
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([head.subarray(4), data])) >>> 0, 0);
  return Buffer.concat([head, data, crc]);
};
const ihdr = Buffer.alloc(13);
ihdr.writeUInt32BE(width, 0);
ihdr.writeUInt32BE(height, 4);
ihdr.set([8, 3, 0, 0, 0], 8);
const png = Buffer.concat([
  buf.subarray(0, 8),
  chunk("IHDR", ihdr),
  chunk("PLTE", Buffer.from(palette.flat())),
  chunk("IDAT", deflateSync(out, { level: 9 })),
  chunk("IEND", Buffer.alloc(0)),
]);
writeFileSync(file, png);
console.log(`${file}: ${width}x${height}, ${palette.length} colours, ${buf.length} -> ${png.length} bytes`);
