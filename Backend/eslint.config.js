import js from '@eslint/js'
import globals from 'globals'
import reactHooks from 'eslint-plugin-react-hooks'
import reactRefresh from 'eslint-plugin-react-refresh'
import tseslint from 'typescript-eslint'

export default tseslint.config(
  {
    ignores: [
      'dist/**',
      '.output/**',
      '.tanstack/**',
      'artifacts/**',
      'playwright-report/**',
      'test-results/**',
      '**/routeTree.gen.ts',
      'deploy/receiver/**'
    ]
  },
  {
    files: ['**/*.{js,mjs,cjs,ts,tsx}'],
    extends: [js.configs.recommended, ...tseslint.configs.recommended],
    languageOptions: {
      globals: { ...globals.browser, ...globals.node }
    },
    plugins: { 'react-hooks': reactHooks },
    rules: {
      'react-hooks/rules-of-hooks': 'error',
      'react-hooks/exhaustive-deps': 'warn',
      '@typescript-eslint/no-unused-vars': [
        'warn',
        {
          argsIgnorePattern: '^_',
          varsIgnorePattern: '^_',
          caughtErrorsIgnorePattern: '^_'
        }
      ],
      '@typescript-eslint/no-explicit-any': 'warn'
    }
  },
  {
    files: ['**/*.tsx'],
    plugins: { 'react-refresh': reactRefresh },
    rules: {
      'react-refresh/only-export-components': [
        'warn',
        { allowConstantExport: true }
      ]
    }
  },
  {
    // Registry components intentionally co-export form hooks and style variants.
    files: ['src/components/auth/**/*.tsx', 'src/components/ui/**/*.tsx'],
    rules: { 'react-refresh/only-export-components': 'off' }
  },
  {
    // Committed tests never focus, skip, defer or retry. The one permitted
    // skip is an environment-gated alias (`const run = url ? test : test.skip`),
    // and the results checks still fail any run in which a test skips.
    files: ['test/**/*.ts', 'e2e/**/*.ts'],
    rules: {
      'no-restricted-syntax': [
        'error',
        {
          selector:
            'CallExpression > MemberExpression.callee[property.name=/^(only|skip|todo|fixme|skipIf|todoIf|if|failing)$/]',
          message: 'Focused, skipped and todo tests must not be committed.'
        },
        {
          selector:
            'MemberExpression[property.name=/^(only|todo|fixme|skipIf|todoIf|if|failing)$/][object.name=/^(test|it|describe)$/]',
          message: 'Focused, skipped and todo tests must not be committed.'
        },
        {
          selector: 'Property[key.name="retry"]',
          message: 'Retried tests hide flaky failures.'
        }
      ]
    }
  }
)
