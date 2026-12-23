import './support.js';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { formatDate } from './index.js';

test('formats a date as YYYY-MM-DD', () => {
  assert.equal(formatDate(new Date(Date.UTC(2026, 11, 23))), '2026-12-23');
});

test('pads single-digit months and days', () => {
  assert.equal(formatDate(new Date(Date.UTC(2026, 0, 5))), '2026-01-05');
});
