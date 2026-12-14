import { defineConfig } from "vite";

export default defineConfig({
  root: "app",
  base: "/grind/",
  envDir: "..",
  publicDir: "public",
  build: {
    outDir: "../dist",
    emptyOutDir: true,
  },
});
