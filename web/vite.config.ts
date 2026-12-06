import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

// `npm run dev` serves the page with hot reload against a running djinn.
const djinn = process.env.DJINN ?? 'http://127.0.0.1:8093';
const api = { target: djinn, changeOrigin: true };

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
      '/ws': { target: djinn.replace(/^http/, 'ws'), ws: true },
      '/api': api, '/track': api, '/stems': api, '/sections': api, '/upload': api,
      '/sw.js': api, '/icon.svg': api, '/favicon.svg': api, '/manifest.webmanifest': api,
    },
  },
});
