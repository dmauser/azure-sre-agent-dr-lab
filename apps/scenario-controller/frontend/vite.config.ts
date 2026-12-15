import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

// The console is served by the controller backend from the same origin, so
// production builds use relative /api paths and the dev server proxies /api to
// a locally running backend (npm start in ../backend, PORT=8080 by default).
export default defineConfig({
  plugins: [react()],
  build: {
    outDir: 'dist',
    sourcemap: false,
    chunkSizeWarningLimit: 900,
  },
  server: {
    port: 5173,
    proxy: {
      '/api': {
        target: process.env.CONTROLLER_URL ?? 'http://localhost:8080',
        changeOrigin: true,
      },
    },
  },
});
