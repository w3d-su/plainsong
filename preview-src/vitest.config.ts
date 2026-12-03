import { defineConfig } from "vitest/config";

export default defineConfig({
  server: {
    fs: {
      allow: [".."],
    },
  },
  test: {
    environment: "jsdom",
    // Vitest empties CSS modules; the ASCII Glass stylesheet test reads its rules.
    css: { include: [/ascii-glass\.css/] },
  },
});
