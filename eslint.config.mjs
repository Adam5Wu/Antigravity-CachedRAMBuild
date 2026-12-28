import { createPluginEslintConfig } from './shared/lint/eslint.config.mjs';

export default [
  ...createPluginEslintConfig({
    nodeFiles: ['eslint.config.mjs', 'sidecars/**/*.mjs', 'tests/**/*.mjs'],
    browserFiles: ['sidecars/manager/app.js', 'sidecars/manager/ui/*.js'],
    ignores: ['**/node_modules/**', '**/dist/**', '**/shared/**'],
  }),
];
