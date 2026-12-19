import { defineConfig, loadEnv } from 'vite';
import { embeddedGames, embeddedGameUrl } from './src/embedded-games.js';
import { validateClientConfig, securityMeta } from './scripts/security-policy.mjs';

export default defineConfig(({ mode, command }) => {
  const env = loadEnv(mode, process.cwd(), 'VITE_');
  const backend = validateClientConfig(env.VITE_SUPABASE_URL, env.VITE_SUPABASE_PUBLISHABLE_KEY);
  const local = backend?.hostname === '127.0.0.1' || backend?.hostname === 'localhost';
  const frames = embeddedGames.filter(game => env[game.flag] === 'true')
    .map(game => embeddedGameUrl(game, local).href);
  return {
    base: '/game-hub/',
    server: {
      host: '127.0.0.1', port: 5173, strictPort: true,
      proxy: {
        ...(env.VITE_ENABLE_RELAY_ROOM === 'true' ? { '/relay-room/': { target: 'http://127.0.0.1:5176', ws: true } } : {}),
        ...(env.VITE_ENABLE_SLING_FIGHT === 'true' ? { '/sling-fight/': { target: 'http://127.0.0.1:5183', ws: true } } : {}),
      },
    },
    plugins: [{
      name: 'browser-security-policy',
      transformIndexHtml: { order: 'post', handler: html => securityMeta(html, backend, command === 'serve' ? 5173 : null, frames) },
    }],
  };
});
