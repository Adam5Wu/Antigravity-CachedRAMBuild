import { createPluginEslintConfig } from './shared/lint/eslint.config.mjs';

export default [
  ...createPluginEslintConfig({
    nodeFiles: ['eslint.config.mjs', 'sidecars/**/*.mjs', 'tests/**/*.mjs'],
    browserFiles: ['sidecars/manager/ui/*.js'],
    ignores: ['**/node_modules/**', '**/dist/**', '**/shared/**'],
  }),
  {
    files: ['eslint.config.mjs', 'sidecars/**/*.mjs', 'tests/**/*.mjs'],
    languageOptions: {
      globals: {
        structuredClone: 'readonly',
      },
    },
  },
  {
    files: ['sidecars/manager/ui/*.js'],
    languageOptions: {
      globals: {
        ResizeObserver: 'readonly',
        getComputedStyle: 'readonly',
      },
    },
  },
];
