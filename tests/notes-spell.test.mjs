/**
 * 输入纠错的前端判定层：只在散文里、只对完整词、从不猜中文词边界。
 * 背景（2026-11-30 实测）：旧逻辑按"光标前任意 2-4 字窗口"判中文，
 * 7.08% 的窗口都会给出建议，几乎全是跨词边界的垃圾（靠本机→考本机）。
 */
import assert from 'node:assert/strict';
import test from 'node:test';
import { proseTarget, loadIgnored, ignoreWord, applyFix, isCjk } from '../web/notes-spell.mjs';

function memStore() {
  const m = new Map();
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => m.set(k, String(v)),
  };
}

const targetOf = (before, after = '', extra = {}) => proseTarget({ before, after, ...extra });

test('latin: only whole prose words, only after a separator', () => {
  assert.deepEqual(targetOf('the recieve '), { start: 4, end: 11, word: 'recieve', kind: 'latin' });
  assert.equal(targetOf('the recieve'), null, 'no separator yet → word not finished');
  assert.equal(targetOf('a `recieve` '), null, 'inline code');
  assert.equal(targetOf('Recieve '), null, 'capitalised = proper noun, leave it alone');
  assert.equal(targetOf('x recieve ').kind, 'latin');
});

test('latin: identifiers, code, paths and flags are never judged', () => {
  const blocked = [
    'file fringedb2 ', 'map ADD_TAGS ', 'see ArgList ', 'run --recieve ',
    'open /usr/recieve ', 'at src/recieve ', 'call recieve(', 'x = recieve(y) ',
    'host 10.0.0.1 ', 'a recieve_x ',
  ];
  for (const before of blocked) {
    assert.equal(targetOf(before), null, `must skip: ${JSON.stringify(before)}`);
  }
  assert.equal(targetOf('the recieve ', '', { inCode: true }), null, 'code fence');
});

test('cjk: only the last two characters are candidates, never a 3-4 char window', () => {
  // 旧逻辑会把「靠本机」整段送检 → 考本机。现在只能看到「本机」。
  assert.deepEqual(targetOf('不靠本机，'), { start: 2, end: 4, word: '本机', kind: 'cjk' });
  assert.deepEqual(targetOf('记彔，'), { start: 0, end: 2, word: '记彔', kind: 'cjk' });
  // 叠字/单字不判
  assert.equal(targetOf('的的，'), null);
  assert.equal(targetOf('好，'), null);
  assert.equal(targetOf('记彔，', '', { inCode: true }), null);
});

test('ignored words stay ignored across sessions', () => {
  const storage = memStore();
  const ignored = loadIgnored({ storage });
  assert.deepEqual([...ignored], []);
  ignoreWord('Recieve', { storage });
  assert.equal(loadIgnored({ storage }).has('recieve'), true);
  assert.equal(targetOf('the recieve ', '', { ignored: loadIgnored({ storage }) }), null);
});

test('applyFix replaces the word in place and keeps the caret after it', () => {
  const doc = 'the recieve one';
  const fix = targetOf('the recieve ');
  assert.deepEqual(applyFix(doc, fix, 'receive'), { from: 4, to: 11, insert: 'receive', anchor: 11 });
  // 词已经变了 → 不采纳（避免错位替换）
  assert.equal(applyFix('the received ', fix, 'receive'), null);
});

test('isCjk covers the unified ideographs the notes use', () => {
  assert.equal(isCjk('记'), true);
  assert.equal(isCjk('彔'), true);
  assert.equal(isCjk('a'), false);
});
