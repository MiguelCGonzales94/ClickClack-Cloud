import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { VitePWA } from "vite-plugin-pwa";

export default defineConfig({
  plugins: [
    react(),
    VitePWA({
      registerType: "autoUpdate",
      // Los iconos viven en /public y se precachean con el resto (globPatterns incluye png/ico).
      includeAssets: ["favicon.ico", "apple-touch-icon.png"],
      manifest: {
        id: "/",
        name: "ClickClak — Marcación",
        short_name: "ClickClak",
        description: "Registro de asistencia en campo con huella o rostro.",
        lang: "es",
        start_url: "/",
        scope: "/",
        display: "standalone",
        orientation: "portrait",
        background_color: "#10192C",
        theme_color: "#10192C",
        // Sin iconos 192/512 Chrome no considera la app instalable: "Añadir a pantalla de inicio"
        // crea un simple acceso directo que abre el navegador con barra de URL.
        icons: [
          { src: "icon-192.png", sizes: "192x192", type: "image/png", purpose: "any" },
          { src: "icon-512.png", sizes: "512x512", type: "image/png", purpose: "any" },
          { src: "icon-maskable-192.png", sizes: "192x192", type: "image/png", purpose: "maskable" },
          { src: "icon-maskable-512.png", sizes: "512x512", type: "image/png", purpose: "maskable" },
        ],
      },
      workbox: {
        globPatterns: ["**/*.{js,css,html,ico,png,svg}"],
        // Las llamadas al backend nunca deben resolverse con el index.html del fallback offline.
        navigateFallbackDenylist: [/^\/api\//],
      },
    }),
  ],
  server: {
    port: 5174,
    // Proxy same-origin: evita depender de CORS/cross-origin fetch del navegador para
    // hablar con el backend en desarrollo (puerto 8080 por defecto, ver application.yml)
    // — el navegador solo ve peticiones a su propio origen, Vite las reenvía por detrás.
    proxy: {
      "/api": {
        target: "http://localhost:8080",
        changeOrigin: true,
      },
    },
  },
});
