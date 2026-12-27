import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { HttpsError } from 'firebase-functions/v2/https';
import { toSafeHttpsError, sanitizeGatewayMessage } from '../safe_errors';

const repoRoot = path.resolve(__dirname, '../../..');

test('1. toSafeHttpsError strips stack traces, Firestore paths, and raw internal errors', () => {
  const err1 = toSafeHttpsError(
    new Error('TypeError: Cannot read properties of undefined at users/u1/trips/t1'),
    'sese_test_ctx'
  );
  assert.equal(err1.code, 'internal');
  assert.doesNotMatch(err1.message, /TypeError|users\/|trips/);

  const err2 = toSafeHttpsError(
    new HttpsError('failed-precondition', 'pending_human_review on driver_verifications/v1'),
    'sese_test_ctx'
  );
  assert.equal(err2.code, 'failed-precondition');
  assert.doesNotMatch(err2.message, /pending_human_review|driver_verifications/);

  const err3 = toSafeHttpsError(
    new HttpsError('invalid-argument', 'Please enter a valid pickup address.'),
    'sese_test_ctx'
  );
  assert.equal(err3.message, 'Please enter a valid pickup address.');
});

test('2. sanitizeGatewayMessage blocks raw Paystack JSON & URLs', () => {
  const raw = sanitizeGatewayMessage('{"status":false,"message":"https://api.paystack.co error"}');
  assert.doesNotMatch(raw, /paystack|https|status/i);

  const safe = sanitizeGatewayMessage('Insufficient funds on card.');
  assert.equal(safe, 'Insufficient funds on card.');
});

test('3. sese_ride & sese_hub UI features contain zero raw e.toString().replace* or ${snapshot.error} leaks', () => {
  const dirs = [
    path.join(repoRoot, 'sese_ride/lib/features'),
    path.join(repoRoot, 'sese_hub/lib/features'),
  ];
  const violations: string[] = [];
  const walk = (dir: string) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (entry.name.endsWith('.dart')) {
        const lines = fs.readFileSync(full, 'utf8').split('\n');
        lines.forEach((line, idx) => {
          if (line.includes('debugPrint(') || line.includes('print(')) return;
          if (
            /\be\.toString\(\)\.replace(All|First)\(/.test(line) ||
            /\$\{(snapshot|snap)\.error\}/.test(line)
          ) {
            violations.push(`${path.relative(repoRoot, full)}:${idx + 1}`);
          }
        });
      }
    }
  };
  dirs.forEach(walk);
  assert.deepEqual(violations, []);
});
