import { cp, mkdir, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const directory = (name) => fileURLToPath(new URL(name, import.meta.url));
const build = spawnSync("npm", ["run", "build"], { cwd: directory("./backoffice/"), stdio: "inherit" });
if (build.status !== 0) process.exit(build.status ?? 1);
await rm(directory("./dist/"), { recursive: true, force: true });
await cp(directory("./site/"), directory("./dist/"), { recursive: true });
await cp(directory("./backoffice/dist/"), directory("./dist/admin/"), { recursive: true });

await mkdir(directory("./dist/fonts/"), { recursive: true });
await Promise.all([
  cp(directory("./backoffice/node_modules/@fontsource/oswald/files/oswald-latin-600-normal.woff2"), directory("./dist/fonts/admin-oswald-600.woff2")),
  cp(directory("./backoffice/node_modules/@fontsource-variable/inter/files/inter-latin-wght-normal.woff2"), directory("./dist/fonts/admin-inter.woff2")),
]);
