import assert from 'node:assert/strict';
import { test } from 'node:test';
import { errorText, errorTextOf } from '../src/errorText.js';

test('known hub errors are translated', () => {
  assert.equal(errorText('Machine is offline.'), 'Машина не в сети.');
  assert.equal(errorText('Read-only workspace access.'), 'В этой команде у вас только просмотр.');
  assert.match(errorText('rpc timeout'), /Машина не ответила/);
  assert.match(errorText('not connected'), /Машина не ответила/);
  assert.match(errorText('нет связи с хабом'), /Машина не ответила/);
});

test('unknown text passes through untouched', () => {
  assert.equal(errorText('clone failed: fatal: x'), 'clone failed: fatal: x');
  assert.equal(errorText(''), '');
});

test('errorTextOf accepts any thrown value', () => {
  assert.equal(errorTextOf(new Error('Machine is offline.')), 'Машина не в сети.');
  assert.equal(errorTextOf('boom'), 'boom');
});

import { signInLabelRu, usageLabelRu } from '../src/labelText.js';

test('usage window labels are translated', () => {
  assert.equal(usageLabelRu('Session (5hr)'), 'Сессия (5 ч)');
  assert.equal(usageLabelRu('Weekly (7 day)'), 'Неделя (7 дней)');
  assert.equal(usageLabelRu('Weekly Fable'), 'Неделя · Fable');
  assert.equal(usageLabelRu('Session (1 week): окно сброшено'), 'Сессия (1 неделя): окно сброшено');
  assert.equal(usageLabelRu('Токены · день'), 'Токены · день');
});

test('service sign-in labels read as words', () => {
  assert.equal(signInLabelRu('tool:term-sh'), 'Служебный вход: term-sh');
  assert.equal(signInLabelRu('tool:tgbot'), 'Служебный вход: tgbot');
  assert.equal(signInLabelRu('iPhone Safari'), 'iPhone Safari');
  assert.equal(signInLabelRu(undefined), undefined);
});
