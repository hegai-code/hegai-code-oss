import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ApiError } from '../src/api.js';
import { formatCountdown, pairAppLink, pairErrorRu, parsePairCode, parsePairHash, svgDataUri } from '../src/pairing.js';

test('the code is XXXX-XXXX, dash and case ignored, lookalikes folded', () => {
  assert.equal(parsePairCode('abcd-1234'), 'ABCD-1234');
  assert.equal(parsePairCode(' ABCD 1234 '), 'ABCD-1234');
  assert.equal(parsePairCode('oooo-iiii'), '0000-1111');
  assert.equal(parsePairCode('ABC-123'), null);
  assert.equal(parsePairCode('ABCD-123U'), null);
});

test('hub error codes become Russian words', () => {
  assert.match(pairErrorRu(new ApiError('expired', 410)), /истёк/);
  assert.match(pairErrorRu(new ApiError('already_claimed', 409)), /уже использован/);
  assert.match(pairErrorRu(new ApiError('whatever', 429)), /Слишком много/);
  assert.match(pairErrorRu(new ApiError('account_inactive', 403)), /не активен/);
  assert.match(pairErrorRu(new ApiError('boom', 500)), /Не удалось/);
  assert.match(pairErrorRu(new TypeError('failed')), /Нет связи/);
});

test('the /pair fragment: only a 43-char base64url secret', () => {
  const s = 'A'.repeat(43);
  assert.equal(parsePairHash(`#p=${s}`), s);
  assert.equal(parsePairHash(`p=${s}`), s);
  assert.equal(parsePairHash('#p=short'), null);
  assert.equal(parsePairHash(`#p=${s}&x=1`), null);
  assert.equal(parsePairHash(''), null);
});

test('app link carries the hub and the secret, encoded', () => {
  assert.equal(pairAppLink('https://h.example', 'a-b_c'), 'ccremote://connect?hub=https%3A%2F%2Fh.example&pair=a-b_c');
});

test('countdown and svg uri', () => {
  assert.equal(formatCountdown(247_000), '4:07');
  assert.equal(formatCountdown(-5), '0:00');
  assert.ok(svgDataUri('<svg/>').startsWith('data:image/svg+xml;charset=utf-8,%3Csvg'));
});
