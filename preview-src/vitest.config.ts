import { defineConfig } from "vitest/config";

export default defineConfig({
  server: {
    fs: {
      allow: [".."],
    },
  },
  test: {
    environment: "jsdom",
    // Vitest replaces CSS with empty strings. The preview stylesheet's own source is read
    // as text by test/glass-themes.test.ts; nothing imports it as a style.
    css: { include: [/src\/styles\/base\.css/] },
  },
});
