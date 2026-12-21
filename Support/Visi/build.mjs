import { build } from 'esbuild'
import { writeFile } from 'node:fs/promises'

// This is the same WebGL entry point mounted by the React component.
const result = await build({
  entryPoints: ['avatar.js'], bundle: true, write: false, minify: true,
  target: 'safari17', legalComments: 'inline'
})
const script = result.outputFiles[0].text
await writeFile('../Assets/Visi.html', `<!doctype html>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<style>html,body,canvas{display:block;width:100%;height:100%;margin:0;overflow:hidden;background:transparent}</style>
<canvas></canvas><script>${script}</script>`)
