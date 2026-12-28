// Native Porffor + Gecko zero-JS WebGPU-only entry point for `about:webgpu-doom`.
//
// Mirrors `WebGPU-DOOM/src/main-postprocess.ts` directly using named imports from
// the `WebGPU-DOOM/` git submodule (since `WebGPU-DOOM/package.json` sets
// `"sideEffects": false`, bare side-effect imports of `main-postprocess.ts` would
// be dropped by esbuild). Compiled with `import.meta.LITE = false` in
// `native/scripts/compile-porffor.mjs`, guaranteeing:
//   - Zero edits inside the `WebGPU-DOOM/` submodule
//   - Full feature set (Metal WebGPU MRT G-buffer, 32 WGSL post-process shaders,
//     Per-Object Filters, Water PBR, Render Packs, Controls UI, WAD loader,
//     Touch/Mobile UI, offline WGSL editor)
//   - Zero WebGL2 backend files (`src/webgl2/*`) bundled into `libwebgpu_doom_porf.a`

import { loadInitialWad } from '../../WebGPU-DOOM/src/wad-store.js';
import { runGame } from '../../WebGPU-DOOM/src/game.js';
import { createWebGPUBackend } from '../../WebGPU-DOOM/src/webgpu/backend.js';
import { createPostProcess } from '../../WebGPU-DOOM/src/webgpu/postprocess.js';
import { wirePostProcessToolbar } from '../../WebGPU-DOOM/src/postprocess-toolbar.js';
import { wirePostProcessEditor } from '../../WebGPU-DOOM/src/postprocess-editor.js';

async function main(): Promise<void> {
  const canvas = document.querySelector<HTMLCanvasElement>('#screen')!;
  const { wad, info } = await loadInitialWad();
  const renderer = await createWebGPUBackend(canvas, wad, { postProcessFactory: createPostProcess });
  wirePostProcessToolbar(canvas, renderer.postProcess!);
  wirePostProcessEditor(canvas, renderer.postProcess!);
  await runGame(canvas, wad, renderer, { wadInfo: info });
}

main().catch((err) => {
  const pre = document.createElement('pre');
  pre.style.cssText = 'color:#f44;padding:1rem;white-space:pre-wrap';
  pre.textContent = err instanceof Error ? err.message : String(err);
  document.body.replaceChildren(pre);
  console.error(err);
});
