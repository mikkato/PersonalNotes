import { defineConfig } from 'vite';
import { VitePWA } from 'vite-plugin-pwa';

export default defineConfig({
  server: {
    proxy: {
      // dev-flow: vite :5173 -> прод-бэкенд (CORS не нужен — прокси same-origin)
      '/api': { target: 'https://jin.mytolm.ru', changeOrigin: true, secure: true },
      '/p': { target: 'https://jin.mytolm.ru', changeOrigin: true, secure: true },
    },
  },
  plugins: [
    VitePWA({
      registerType: 'autoUpdate',
      includeAssets: ['favicon.svg'],
      manifest: {
        name: 'PersonalNotes',
        short_name: 'Notes',
        description: 'Self-hosted E2EE notes — folders, tags, offline-first',
        lang: 'ru',
        dir: 'ltr',
        theme_color: '#2f6fed',
        background_color: '#17171a',
        display: 'standalone',
        start_url: '/',
        icons: [
          { src: '/icons/icon-192.png', sizes: '192x192', type: 'image/png' },
          { src: '/icons/icon-512.png', sizes: '512x512', type: 'image/png' },
          {
            src: '/icons/icon-512.png',
            sizes: '512x512',
            type: 'image/png',
            purpose: 'maskable',
          },
        ],
      },
      workbox: {
        globPatterns: ['**/*.{js,css,html,svg,png,woff2}'],
      },
    }),
  ],
});
