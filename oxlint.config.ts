import { defineConfig } from "oxlint";

export default defineConfig({
  categories: { correctness: "off" },
  ignorePatterns: [
    ".claude/**",
    "**/node_modules/**",
    "**/dist/**",
    "tools/oxlint/anti-slop/**",
  ],
  jsPlugins: [{ name: "anti-slop", specifier: "./tools/oxlint/anti-slop/index.ts" }],
  rules: {
    "typescript/no-floating-promises": "error",
    "anti-slop/no-chained-type-assertions": "error",
    "anti-slop/no-widen-then-assert": "error",
    "anti-slop/no-conditional-empty-object-spread": "error",
    "anti-slop/no-reflect-apply": "error",
    "anti-slop/no-reflect-get": "error",
    "anti-slop/no-unknown-type-aliases": "error",
    "anti-slop/no-reduce-accumulator-copy": "error",
    "anti-slop/no-object-parameters": "warn",
  },
  overrides: [
    {
      files: ["**/*.test.{ts,tsx}", "**/test/**"],
      rules: {
        "anti-slop/no-module-mocking": "warn",
        // node:test registers each top-level test() itself and the runner awaits them
        // all; awaiting or voiding every call would be noise.
        "typescript/no-floating-promises": "off",
      },
    },
  ],
});
