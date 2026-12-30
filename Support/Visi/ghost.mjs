import { readFile } from 'node:fs/promises'

// Lets Visi's round face turn into a ghost: the head keeps its crown, eyes and
// feelings, and falls from its widest point into a draped sheet with a
// scalloped hem. uGhost runs from 0, Visi as designed, to 1, the ghost. The edits are applied to the pinned visi-react sources while
// bundling, so node_modules stays untouched. An edit that no longer matches
// exactly once stops the build.
const shader = [
  // The sheet. Heights are shares of the head's half height, 1 at the crown.
  ['float headWidth(float y) {', `uniform float uGhost;       // 0 the face, 1 the ghost
const float WAIST = -0.2;   // where the head is widest and the sheet starts to fall
const float HEM = -1.42;    // the middle of the hem
const float SCALLOP = 0.13; // how deep its scallops are cut

// 0 at the waist and 1 at the hem.
float draped(float y) {
  return clamp((WAIST - y / uHead.y) / (WAIST - HEM), 0.0, 1.2);
}

float skullWidth(float y) {`],
  ['// The shoulders widen from the neck out,', `// How far down the head's widths are read: its chin, or a little past the hem.
float lowest() {
  return uHead.y * mix(-1.0, 1.2 * HEM, uGhost);
}

float headWidth(float y) {
  if (uGhost <= 0.0) return skullWidth(y);
  float t = draped(y);
  // On the way the jaw stretches down with the hem, so the sheet never grows out of the chin as a stub.
  float waist = WAIST * uHead.y;
  float jaw = y > waist ? y : waist + (y - waist) * (-uHead.y - waist) / (lowest() - waist);
  return mix(skullWidth(jaw), skullWidth(max(y, waist)) * (1.0 + 0.1 * t * t), uGhost);
}

// Set once a pixel in main(): where it is on the sheet, upright and at its resting height.
// The hem is cut by this and not by the turning head, so its scallops keep their
// width on a sideways look and its underside never shows.
vec2 gSheet;

// The height of the hem. It falls from the chin as the ghost appears. Three round scallops, which ripple as it floats.
float hemAt(float x) {
  float along = 4.7124 * x / headWidth(HEM * uHead.y) + 0.3 * sin(1.7 * uClock);
  float c = cos(along);
  return uHead.y * mix(-1.05, HEM + SCALLOP * (0.5 - sqrt(c * c + 0.015)), uGhost);
}

// The shoulders widen from the neck out,`],
  ['float low = max(y - reach, -uHead.y);', 'float low = max(y - reach, lowest());'],
  // The sheet swings a little behind the head, most at the hem.
  ['return vec3(p.x, uHead.z + (p.y - uHead.z) / uTall, p.z);', `float y = uHead.z + (p.y - uHead.z) / uTall;
  float t = draped(y);
  return vec3(p.x - 0.014 * uGhost * t * t * sin(1.25 * uClock - 1.6 * t), y, p.z);`],
  [`float y = clamp(p.y, -uHead.y, uHead.y);
  float w = headWidth(y);`, `float y = clamp(p.y, lowest(), uHead.y);
  float w = headWidth(y);`],
  [`float past = abs(p.y) - uHead.y;
  return past > 0.0 ? length(vec2(max(d, 0.0), past)) : d;`, `float past = (uGhost > 0.0 ? p.y : abs(p.y)) - uHead.y;
  if (past > 0.0) return length(vec2(max(d, 0.0), past));
  if (uGhost <= 0.0) return d;
  return smax(d, 0.8 * (hemAt(gSheet.x) - gSheet.y), 0.014);`],
  [`float y = clamp(p.y, -uHead.y, uHead.y);
  vec2 depth = depthAt(y);
  vec2 q`, `float y = clamp(p.y, lowest(), uHead.y);
  vec2 depth = depthAt(y);
  vec2 q`],
  ['uHead.y * max(uTall, 1.0))) + 0.4', 'mix(1.0, 1.6, uGhost) * uHead.y * max(uTall, 1.0))) + 0.4'],
  ['float t = 0.0;\n  float nearest', `gSheet = mat2(cos(uTurn.z), sin(uTurn.z), -sin(uTurn.z), cos(uTurn.z)) * (ro.xy - pivot.xy) + pivot.xy;
  gSheet = unstretch(vec3(gSheet, 0.0)).xy;
  float t = 0.0;
  float nearest`],
  // The feeling's colours run from the crown to the hem.
  ['vec3 share = mix(unstretch(local), spun, gShape) / headHalf;', `vec3 share = mix(unstretch(local), spun, gShape) / headHalf;
    float drape = draped(gSheet.y);
    float hem = mix(-1.0, HEM, uGhost);
    share.y = mix(-1.0, 1.0, (share.y - hem) / (1.0 - hem));`],
  // Pale in the middle and tinted by the feeling towards the outline. The hem thins out.
  ['// The crown pales towards its outline.', `headColor = mix(headColor, vec3(1.0), uGhost * (0.66 - 0.4 * rim * rim - 0.1 * drape));
    headAlpha *= 1.0 - 0.22 * uGhost * smoothstep(0.5, 1.1, drape);
    // The crown pales towards its outline.`],
  ['headAlpha *= 1.0 - 0.45 *', 'headAlpha *= 1.0 - mix(0.45, 0.2, uGhost) *'],
  // Dark eyes in a pale sheet.
  ['clamp(glow * 0.75, 0.0, 1.0)', 'clamp(glow * mix(0.75, 0.3, uGhost), 0.0, 1.0)'],
  ['headColor = mix(headColor, vec3(1.0), core);', 'headColor = mix(headColor, mix(vec3(1.0), vec3(0.09, 0.08, 0.21), uGhost), core);']
]

const render = [
  // `ghost` in the options asks for the ghost. It eases in and out, except on the first frame and when still.
  ['let clock = 0;', 'let clock = 0;\n    let ghostAt = null;\n    let ghost = 0;'],
  ['const face = live.framing === "face";', `const face = live.framing === "face";
        if (live.ghost !== undefined) {
            const wantedGhost = live.ghost ? 1 : 0;
            ghostAt = still || ghostAt === null ? wantedGhost : ghostAt + Math.max(-dt / 0.7, Math.min(dt / 0.7, wantedGhost - ghostAt));
            ghost = smooth(ghostAt);
        }
        program.set("uGhost", ghost);`],
  ['return {\n        update(next) {', 'return {\n        ghost: () => ghost,\n        update(next) {'],
  // The sheet hangs below the head, so the portrait frames both and floats slowly.
  ['program.set("uUnit", (framing?.unit ?? unitPx(size)) * dpr);', 'program.set("uUnit", (framing?.unit ?? unitPx(size)) * (1 - 0.14 * ghost) * dpr);'],
  ['program.set("uLift", framing?.lift ?? HEAD_LIFT);', 'program.set("uLift", (framing?.lift ?? HEAD_LIFT) + ghost * (0.043 + (still ? 0 : 0.006 * Math.sin(clock * 1.5))));']
]

function patched(source, edits, path) {
  for (const [from, to] of edits) {
    if (source.split(from).length !== 2) throw new Error(`ghost: expected one match in ${path} for: ${from}`)
    source = source.replace(from, () => to)
  }
  return source
}

export const ghost = {
  name: 'ghost',
  setup(build) {
    for (const [filter, edits] of [[/visi-react\/dist\/core\/shader\/shader\.js$/, shader], [/visi-react\/dist\/core\/render\.js$/, render]]) {
      build.onLoad({ filter }, async ({ path }) => ({ contents: patched(await readFile(path, 'utf8'), edits, path), loader: 'js' }))
    }
  }
}
