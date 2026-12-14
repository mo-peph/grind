import { copyFile, cp } from "node:fs/promises";

await copyFile("dist/index.html", "index.html");
await copyFile("dist/favicon.svg", "favicon.svg");
await cp("dist/assets", "assets", { recursive: true });
await cp("dist/pets", "pets", { recursive: true });
