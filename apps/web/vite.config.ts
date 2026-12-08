import react from "@vitejs/plugin-react";
import { defineConfig, type Plugin } from "vitest/config";
import { fillPage, locale } from "./src/locale";

// The page shell's language, direction, title, description and noscript text come from the locale
// (src/locale.ts, ADR 0136): index.html holds %LOCALE_*% placeholders, filled first, before any other
// plugin reads the page. A placeholder the locale has no value for fails the build (and the dev server).
const localePage: Plugin = {
  name: "rarebit-locale-page",
  transformIndexHtml: { order: "pre", handler: (html) => fillPage(html, locale) },
};

export default defineConfig({
  // Relative asset URLs: the same build works at / and under a path prefix (a path-based preview).
  base: "./",
  plugins: [localePage, react()],
  // assetsInlineLimit 0: every asset is a file, never a data: URL inlined into the CSS. The page's
  // Content-Security-Policy allows fonts from its own origin only (apps/web/nginx.conf), and Vite
  // would inline the smallest font subsets; as files they're also cached once across builds.
  build: { target: "es2022", sourcemap: true, assetsInlineLimit: 0 },
  server: {
    // `npm run dev` plays against the local stack (make up) through its nginx.
    proxy: { "/socket.io": { target: "http://127.0.0.1:8080", ws: true } },
    // A checkout on a Windows drive under WSL (/mnt/...) sends no file-change events into WSL:
    // poll, or edits never reach the page.
    watch: process.cwd().startsWith("/mnt/") ? { usePolling: true, interval: 300 } : undefined,
  },
  test: { environment: "node", include: ["test/**/*.test.ts"] },
});
