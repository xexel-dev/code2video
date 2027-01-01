#!/usr/bin/env node
// Unduh three.js 0.169.0 (versi di package.json Toko Penukar Ingatan)
// + examples RoomEnvironment/RoundedBoxGeometry/Reflector/GLTFLoader/
// postprocessing (EffectComposer dkk) dari jsDelivr,
// konversi ESM -> script klasik window.__THREE + window.__THREE_EXAMPLES,
// tulis ke Code2Video/Vendor/three-vendor.js (+ LICENSE-three.txt).
// Pakai: node tools/vendor-three.mjs
import { execFileSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const VERSION = '0.169.0';
const base = `https://cdn.jsdelivr.net/npm/three@${VERSION}`;
async function get(path) {
  // curl, bukan fetch: fetch Node tidak lewat proxy VM ini.
  return execFileSync('curl', ['-sfL', '--retry', '5', '--max-time', '120', base + path],
    { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
}

let three = await get('/build/three.module.min.js');
const m = three.match(/export\{([^}]*)\};?\s*$/);
if (!m) throw new Error('daftar export three tidak ditemukan');
const pairs = m[1].split(',').map((s) => s.trim()).filter(Boolean).map((s) => {
  const p = s.split(/\s+as\s+/);
  return p.length === 2 ? `${p[1]}:${p[0]}` : `${p[0]}:${p[0]}`;
});
three = three.slice(0, m.index);

let out = `// three.js ${VERSION} (MIT, lihat LICENSE-three.txt) + examples RoomEnvironment/RoundedBoxGeometry/Reflector/GLTFLoader/postprocessing,\n`
  + `// dikonversi dari ESM ke script klasik: window.__THREE + window.__THREE_EXAMPLES.\n`
  + `// Regenerasi: node tools/vendor-three.mjs\n(function(){\n'use strict';\n${three}\n`
  + `window.__THREE={${pairs.join(',')}};\nwindow.__THREE_EXAMPLES={};\n`;
for (const [path, name] of [
  ['/examples/jsm/environments/RoomEnvironment.js', 'RoomEnvironment'],
  ['/examples/jsm/geometries/RoundedBoxGeometry.js', 'RoundedBoxGeometry'],
  ['/examples/jsm/objects/Reflector.js', 'Reflector'],
  ['/examples/jsm/loaders/GLTFLoader.js', 'GLTFLoader'],
  // Postprocessing: urutan dependensi dulu (Pass/shader), baru pass-nya.
  ['/examples/jsm/postprocessing/Pass.js', 'Pass'],
  ['/examples/jsm/shaders/CopyShader.js', 'CopyShader'],
  ['/examples/jsm/shaders/LuminosityHighPassShader.js', 'LuminosityHighPassShader'],
  ['/examples/jsm/shaders/OutputShader.js', 'OutputShader'],
  ['/examples/jsm/postprocessing/ShaderPass.js', 'ShaderPass'],
  ['/examples/jsm/postprocessing/MaskPass.js', 'MaskPass'],
  ['/examples/jsm/postprocessing/EffectComposer.js', 'EffectComposer'],
  ['/examples/jsm/postprocessing/RenderPass.js', 'RenderPass'],
  ['/examples/jsm/postprocessing/UnrealBloomPass.js', 'UnrealBloomPass'],
  ['/examples/jsm/postprocessing/OutputPass.js', 'OutputPass'],
]) {
  let code = await get(path);
  code = code.replace(/import\s*\{([^}]*)\}\s*from\s*'three';/g,
    (_, names) => `const {${names}}=window.__THREE;`);
  // Import antar-examples (mis. '../shaders/CopyShader.js') diambil
  // dari __THREE_EXAMPLES yang sudah dimuat sebelumnya.
  code = code.replace(/import\s*\{([^}]*)\}\s*from\s*'\.[^']*';/g,
    (_, names) => `const {${names}}=window.__THREE_EXAMPLES;`);
  code = code.replace(new RegExp(`export\\s*\\{\\s*${name}\\s*\\};?`), '');
  // Pass.js mengekspor Pass + FullScreenQuad sekaligus.
  code = code.replace(/export\s*\{([^}]*)\};?/,
    (_, names) => names.split(',').map((s) => s.trim()).filter(Boolean)
      .map((n) => `window.__THREE_EXAMPLES.${n}=${n};`).join('\n'));
  if (/^\s*(import|export)\s/m.test(code)) throw new Error(`${name} masih punya import/export`);
  out += `(function(){\n${code}\nwindow.__THREE_EXAMPLES.${name}=${name};\n})();\n`;
}
out += '})();\n';

const root = new URL('..', import.meta.url).pathname;
const dir = join(root, 'Code2Video/Vendor');
mkdirSync(dir, { recursive: true });
writeFileSync(join(dir, 'three-vendor.js'), out);
writeFileSync(join(root, 'android/app/src/main/assets/three-vendor.js'), out);
writeFileSync(join(dir, 'LICENSE-three.txt'), await get('/LICENSE'));
console.log(`three-vendor.js ${out.length} byte, ${pairs.length} export`);
