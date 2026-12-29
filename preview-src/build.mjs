// Builds the preview bundle into App/Resources/preview/ (project-reference.md §7.4).
// The output is COMMITTED so the app builds without Node installed.
import { build, transform } from "esbuild";
import { cpSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

const outDir = process.env.PREVIEW_BUNDLE_OUTPUT_DIR || "../App/Resources/preview";
mkdirSync(outDir, { recursive: true });

const rawBaseCSS = readFileSync("src/styles/base.css", "utf8");
const katexCSS = woff2OnlyFontSources(readFileSync("node_modules/katex/dist/katex.min.css", "utf8"));
const minifiedBaseCSS = (await transform(rawBaseCSS, { loader: "css", minify: true })).code.trim();
const css = [minifiedBaseCSS, katexCSS].join("\n");

const common = {
  bundle: true,
  minify: true,
  format: "iife",
  target: ["safari17"],
  // micromark-extension-mdxjs imports acorn's ESM build while acorn-jsx requires its
  // CommonJS build; without this both copies (~120 KB) land in the bundle.
  alias: { acorn: resolve("node_modules/acorn/dist/acorn.mjs") },
};

await build({
  ...common,
  entryPoints: ["src/index.ts"],
  // WebKit file origins deny CSSOM access to linked bundle.css. Split base vs KaTeX CSS
  // so non-math HTML exports omit KaTeX CSS and all 20 woff2 fonts (~36x smaller output).
  define: {
    __PLAINSONG_BASE_CSS__: JSON.stringify(minifiedBaseCSS),
    __PLAINSONG_KATEX_CSS__: JSON.stringify(katexCSS),
  },
  globalName: "PlainsongPreview",
  outfile: `${outDir}/bundle.js`,
});
// Loaded on the first diagram by src/mermaid.ts.
await build({
  ...common,
  entryPoints: ["src/mermaid-entry.ts"],
  globalName: "PlainsongMermaid",
  outfile: `${outDir}/mermaid.js`,
});
writeFileSync(`${outDir}/index.html`, readFileSync("src/index.html", "utf8"));
writeFileSync(`${outDir}/bundle.css`, css);
rmSync(`${outDir}/fonts`, { recursive: true, force: true });
mkdirSync(`${outDir}/fonts`);
const fontFiles = readdirSync("node_modules/katex/dist/fonts")
  .filter((name) => name.endsWith(".woff2"))
  .sort();
for (const name of fontFiles) {
  cpSync(`node_modules/katex/dist/fonts/${name}`, `${outDir}/fonts/${name}`);
}
writeFileSync(
  `${outDir}/font-manifest.json`,
  `${JSON.stringify({ format: "woff2", files: fontFiles }, null, 2)}\n`,
);
console.log(`preview bundle written to ${outDir}/`);

/** WebKit always picks the woff2 source and static export embeds only woff2, so drop woff/ttf fallbacks. */
function woff2OnlyFontSources(input) {
  const stripped = input.replace(
    /,url\(fonts\/KaTeX_[A-Za-z0-9-]+\.(?:woff|ttf)\) format\("(?:woff|truetype)"\)/g,
    "",
  );
  if (/\.(?:woff|ttf)\)/.test(stripped)) {
    throw new Error("katex.min.css still references woff/ttf fonts after stripping");
  }
  return stripped;
}
