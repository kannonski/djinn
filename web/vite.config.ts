import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

// `npm run dev` serves the page with hot reload against a running seyir.
const seyir = process.env.SEYIR ?? 'http://127.0.0.1:8093';
// The Host kept: seyir tells its own computer's page from a phone's by it.
const api = { target: seyir };

export default defineConfig({
  plugins: [svelte()],
  publicDir: 'public',
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    modulePreload: false,
    // Fixed names: build.zig embeds exactly these files.
    rollupOptions: { output: { entryFileNames: 'app.js', assetFileNames: 'app[extname]', inlineDynamicImports: true } },
  },
  server: {
    proxy: {
      '/ws': { target: seyir.replace(/^http/, 'ws'), ws: true },
      '/api': api, '/track': api, '/stems': api, '/sections': api, '/upload': api,
      '/sw.js': api, '/icon.svg': api, '/favicon.svg': api, '/manifest.webmanifest': api,
    },
  },
});
