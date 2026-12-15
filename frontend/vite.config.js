// vite.config.js - dev server on port 5173 (the backend allows this origin in CORS)
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

export default defineConfig({
  plugins: [react()],
  server: { port: 5173 },
});