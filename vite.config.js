import { defineConfig } from "vite";

export default defineConfig({
  root: "app",
  base: "/MoPe/",
  envDir: "..",
  publicDir: "public",
  build: {
    outDir: "../dist",
    emptyOutDir: true,
  },
});
