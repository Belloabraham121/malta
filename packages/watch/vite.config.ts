import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

// Malta Watch is read-only and local: bound to 127.0.0.1 only (docs/design/cli-and-watch.md).
export default defineConfig({
  root: __dirname,
  plugins: [react()],
  server: { host: "127.0.0.1", port: 7456, strictPort: true },
  preview: { host: "127.0.0.1", port: 7456, strictPort: true },
  build: { outDir: "dist", emptyOutDir: true },
});
