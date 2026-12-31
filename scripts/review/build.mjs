// Pack only the screenshots and recordings selected in a private review manifest.
// Usage: node scripts/review/build.mjs path/to/review.json output.html
// The manifest supplies before/after version labels, a subtitle and items grouped by area.
// Each item has id, area, title, summary and changes. For comparisons, before/after are
// matching PNGs relative to the manifest. Each change carries text and optional before/after
// rectangles [left, top, width, height] in percent. A silent MP4 clip also needs a caption.
import { readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs'
import { basename, dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createHash, randomUUID } from 'node:crypto'

const [, , input, output] = process.argv
if (!input || !output || !output.endsWith('.html')) throw Error('Expected a review manifest and an output .html path')
const manifest = JSON.parse(readFileSync(input, 'utf8'))
const template = readFileSync(new URL('./review.html', import.meta.url), 'utf8').replaceAll('\r\n', '\n')
const script = template.match(/<script>([\s\S]*?)<\/script>/)?.[1]
if (!script || !template.includes('sha256-REVIEW_SCRIPT') || !template.includes('<!-- review-data -->')) throw Error('Incomplete review template')
const scriptHash = createHash('sha256').update(script).digest('base64')
const files = new Map()
const images = {}
const clips = new Set()
const ids = new Set()

// Window captures can carry EXIF and XMP. Keep the native pixels and color profile,
// leaving out descriptions, dates, other metadata and any data following the image.
const displayChunks = new Set(['IHDR', 'PLTE', 'tRNS', 'sRGB', 'cICP', 'gAMA', 'cHRM', 'iCCP', 'IDAT', 'IEND'])
function screenshot(name) {
  const bytes = readFileSync(resolve(dirname(input), name))
  if (bytes.toString('hex', 0, 8) !== '89504e470d0a1a0a') throw Error(`Expected a PNG: ${name}`)
  const parts = [bytes.subarray(0, 8)]
  let pixels = false
  for (let pos = 8; pos + 12 <= bytes.length;) {
    const type = bytes.toString('latin1', pos + 4, pos + 8)
    const end = pos + 12 + bytes.readUInt32BE(pos)
    if (end > bytes.length || (pos === 8 && (type !== 'IHDR' || end !== 33))) break
    if (displayChunks.has(type)) parts.push(bytes.subarray(pos, end))
    if (type === 'IDAT') pixels = true
    if (type === 'IEND' && pixels) return Buffer.concat(parts)
    pos = end
  }
  throw Error(`Incomplete screenshot: ${name}`)
}

function image(name) {
  const png = screenshot(name)
  const id = createHash('sha256').update(png).digest('hex')
  if (!files.has(id)) {
    files.set(id, `<script type="application/octet-stream" id="png-${id}">${png.toString('base64')}</script>`)
    images[id] = { w: png.readUInt32BE(16), h: png.readUInt32BE(20) }
  }
  return id
}

function recording(name) {
  const mp4 = readFileSync(resolve(dirname(input), name))
  if (mp4.toString('ascii', 4, 8) !== 'ftyp') throw Error(`Expected an MP4: ${name}`)
  const id = createHash('sha256').update(mp4).digest('hex')
  if (!files.has(id)) {
    files.set(id, `<script type="application/octet-stream" id="mp4-${id}">${mp4.toString('base64')}</script>`)
    clips.add(id)
  }
  return id
}

function checkBoxes(boxes, id) {
  for (const box of boxes) {
    if (!box) continue
    const [x, y, w, h] = box
    if (box.length !== 4 || !box.every(Number.isFinite) || x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > 100.01 || y + h > 100.01) {
      throw Error(`Invalid percentage bounds in ${id}: ${box}`)
    }
  }
}

const { before, after, subtitle, source, recordingSource } = manifest
const text = value => typeof value === 'string' && value.trim().length > 0
if (!text(before) || !text(after) || !Array.isArray(manifest.items) || !manifest.items.length) throw Error('Expected before, after and items')
const items = []
for (const item of manifest.items) {
  const { id, area, title, summary, changes } = item
  if (typeof id !== 'string' || !/^[a-z0-9-]+$/.test(id) || ids.has(id) || ![area, title, summary].every(text) || !Array.isArray(changes) || !changes.length) {
    throw Error(`Invalid or duplicate review item: ${id}`)
  }
  ids.add(id)
  // A private manifest may also contain capture paths, QA notes and test results.
  const entry = { id, area, title, summary, changes: [] }
  if (item.before || item.after) {
    if (!item.before || !item.after) throw Error(`Expected two screenshots: ${id}`)
    entry.before = image(item.before)
    entry.after = image(item.after)
    if (text(item.source)) entry.source = item.source
    const a = images[entry.before]
    const b = images[entry.after]
    if (a.w !== b.w || a.h !== b.h) throw Error(`Mismatched screenshot dimensions: ${id}`)
    if (entry.before === entry.after) throw Error(`Identical screenshots: ${id}`)
  }
  if (item.clip) {
    if (!item.before || !text(item.caption)) throw Error(`Expected a comparison and recording description: ${id}`)
    entry.clip = recording(item.clip)
    entry.caption = item.caption
  }
  for (const change of changes) {
    if (!text(change.text)) throw Error(`Missing explanation in ${id}`)
    if ((change.before || change.after) && !item.before) throw Error(`Highlight without a screenshot in ${id}`)
    checkBoxes([change.before, change.after], id)
    entry.changes.push({ text: change.text, before: change.before, after: change.after })
  }
  entry.revision = createHash('sha256').update(JSON.stringify(entry)).digest('hex')
  items.push(entry)
}
const logo = image(fileURLToPath(new URL('../../resources/Mark.png', import.meta.url)))
const data = JSON.stringify({
  before, after, subtitle: text(subtitle) ? subtitle : undefined, source: text(source) ? source : undefined,
  recordingSource: text(recordingSource) ? recordingSource : undefined, items, logo, images
}).replaceAll('<', '\\u003c')
const html = template.replace('sha256-REVIEW_SCRIPT', `sha256-${scriptHash}`).replace('<!-- review-data -->', () =>
  `<script type="application/json" id="review-data">${data}</script>\n${[...files.values()].join('\n')}`)
// Publish the complete file at once, even if the previous copy had wider permissions.
const pending = resolve(dirname(output), `.${basename(output)}.${randomUUID()}`)
try {
  writeFileSync(pending, html, { flag: 'wx', mode: 0o600 })
  renameSync(pending, output)
} catch (error) {
  if (error.code !== 'EEXIST') {
    try { unlinkSync(pending) } catch {}
  }
  throw error
}
console.log(`${items.length} changes, ${Object.keys(images).length - 1} unique screenshots, ${clips.size} recordings · ${(Buffer.byteLength(html) / 1048576).toFixed(1)} MiB`)
