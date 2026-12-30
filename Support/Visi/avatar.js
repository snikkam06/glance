import { createVisi } from './node_modules/visi-react/dist/core/state.js'
import { mount } from './node_modules/visi-react/dist/core/render.js'
import { canAccent } from './node_modules/visi-react/dist/core/accents.js'

const canvas = document.querySelector('canvas')
const visi = createVisi({
  figure: 'sprout', restingMood: 'calm', followPointer: false, ballWhileWorking: false
})
const framing = 'face'
const view = mount(canvas, visi, { framing })
const activities = {
  resting: visi.idle, listening: visi.listen, thinking: visi.think,
  working: visi.work, typing: visi.work, speaking: visi.speak
}

// Visi springs towards element targets. A fixed vector would snap the head
// into place and reset the blink timer every time the pointer moved.
const marker = document.createElement('span')
marker.style.cssText = 'position:fixed;width:2px;height:2px;pointer-events:none'
document.body.append(marker)
const reference = { current: marker }
let state = {}
let nextBeat, release, lastGesture
let lastBeat = -Infinity
let listeningSince
let scanSide = 1
let mood

function look(x, y) {
  marker.style.left = (50 + 50 * x) + '%'
  marker.style.top = (50 - 50 * y) + '%'
  view.update({ framing, still: state.still, ghost: state.ghost ?? false, target: x || y ? reference : null })
}

function focus() {
  if (state.speaking) look(0, 0)
  else if (state.x || state.y) look(state.x, state.y)
  else if (state.activity === 'typing') look(0, -0.6)
  else look(0, 0)
}

function gesture(choices, size = 1) {
  if (state.still) return
  const pool = choices.filter(name => name !== lastGesture || state.preview)
  if (!pool.length) return
  const name = pool[Math.floor(Math.random() * pool.length)]
  lastGesture = name
  lastBeat = performance.now()
  clearTimeout(release)
  // Most accents require Visi's speaking motion. Silence the synthetic
  // voice rhythm during the gesture and resume the latest task afterwards.
  if (!canAccent(visi.state.activity, name)) {
    visi.speak()
    visi.voice(0)
  }
  visi.accent(name, { size, speed: 0.9 + Math.random() * 0.25 })
  release = setTimeout(() => {
    release = null
    activities[state.activity]()
    if (state.activity === 'speaking') visi.voice(null)
    focus()
  }, 850)
}

function schedule() {
  clearTimeout(nextBeat)
  if (state.still || state.preview || document.hidden) return
  const idle = state.activity === 'resting'
  const delay = idle ? 4800 + Math.random() * 5000 : 1900 + Math.random() * 1800
  nextBeat = setTimeout(() => {
    if (!state.turn && !release && !document.hidden && performance.now() - lastBeat > 1500) {
      if (state.speaking) {
        if (performance.now() - listeningSince > 2700) visi.feel('curious', { hold: 1.4 })
        gesture(['soft-nod', 'tilt', 'lean-in'], 0.8)
      } else if (!state.x && !state.y && state.activity !== 'speaking') {
        const searching = state.activity === 'thinking' || state.activity === 'working'
        gesture(searching ? ['eye-lead', 'glance', 'tilt'] : ['tilt', 'small-beat', 'soft-nod'], idle ? 0.48 : 0.68)
        if (searching) {
          scanSide *= -1
          look(scanSide * (0.3 + Math.random() * 0.35), -0.25)
        }
      }
    }
    schedule()
  }, delay)
}

// A temporary held feeling returns to the current base, including after a correction.
window.updateAvatar = next => {
  const prior = state
  state = next
  const changed = next.activity !== prior.activity || next.preview !== prior.preview ||
    next.still !== prior.still || next.speaking !== prior.speaking
  const cue = next.turn && next.turn !== prior.turn
  if (next.speaking && !prior.speaking) listeningSince = performance.now()
  if (next.still || cue || next.preview !== prior.preview || next.speaking !== prior.speaking ||
      (prior.turn && !next.turn)) {
    clearTimeout(release)
    release = null
  }
  if (!release) activities[next.activity]()
  let feeling = next.expression
  if (!next.turn && !next.preview) {
    if (next.speaking) feeling = 'warm'
    else if (next.mood < -0.25 && ['calm', 'neutral', 'curious'].includes(feeling)) feeling = 'unsure'
    else if (next.mood > 0.2 && ['neutral', 'calm'].includes(feeling)) feeling = 'warm'
  }
  if (mood !== feeling || changed) {
    mood = feeling
    visi.setRestingMood(feeling)
    visi.feel(null, { over: next.turn ? 0.32 : 0.72 })
  }
  focus()
  if (cue && next.accent) gesture([next.accent])
  else if (next.activity === 'listening' && next.level > 0 && !prior.level &&
           performance.now() - lastBeat > 1300) {
    gesture(['soft-nod', 'tilt'], 0.65 + next.level * 0.55)
  }
  if (changed || !nextBeat) schedule()
}
document.addEventListener('visibilitychange', schedule)
canvas.addEventListener('webglcontextrestored', () => location.reload())

// Sample only Visi's own canvas, after the WebGL draw and before compositing.
// Skip the eyes, transparent edge and near-white highlights. The two bands
// follow the actual shader drift and blends between expressions.
// The ghost's sheet is mostly white. Take that share back out, so the native
// controls get the feeling's own color and stay legible.
const SHEET = 0.55
const undyed = channel => {
  const white = SHEET * view.ghost()
  return Math.max(0, (channel - 255 * white) / (1 - white))
}
const swatch = document.createElement('canvas')
swatch.width = swatch.height = 18
const sampler = swatch.getContext('2d', { willReadFrequently: true })
window.visiPalette = () => new Promise(resolve => requestAnimationFrame(() => {
  if (!canvas.width || !canvas.height || !sampler) return resolve(null)
  sampler.drawImage(canvas, 0, 0, 18, 18)
  const pixels = sampler.getImageData(0, 0, 18, 18).data
  const colors = []
  for (const side of [-1, 1]) {
    let red = 0, green = 0, blue = 0, total = 0
    for (let i = 0; i < pixels.length; i += 4) {
      const column = (i / 4) % 18, row = Math.floor(i / 72)
      const distance = side * (column + row - 17)
      if (distance < 0) continue
      const r = pixels[i], g = pixels[i + 1], b = pixels[i + 2]
      if (pixels[i + 3] < 190 || Math.min(r, g, b) > 236 ||
          (view.ghost() > 0.5 && Math.max(r, g, b) < 110)) continue
      const weight = (1 + distance) * (1 + (Math.max(r, g, b) - Math.min(r, g, b)) / 36)
      red += r * weight
      green += g * weight
      blue += b * weight
      total += weight
    }
    if (!total) return resolve(null)
    colors.push(...[red, green, blue].map(channel => Math.round(undyed(channel / total))))
  }
  resolve(colors)
}))
