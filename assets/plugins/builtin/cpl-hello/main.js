// cpl-hello: the smallest plugin — one line in the footer.
//
// The host calls `render(slot, inputs)` and expects a GenUI tree back. Everything
// that touches the outside world is a promise: `cuplivo.store` is a host call,
// and the host answers it only after its capability gate says this plugin was
// granted `storage`.

async function render(slot) {
  if (slot !== 'chat.footer') return null;

  const stored = await cuplivo.store('get', 'calls.json');
  const count = Number(stored || 0) + 1;
  await cuplivo.store('set', 'calls.json', count);

  return {
    type: 'Row',
    gap: 'small',
    distribution: 'fit',
    children: [
      { type: 'Text', text: '你好，我是插件' },
      { type: 'Badge', text: `第 ${count} 次`, tone: 'neutral' },
    ],
  };
}
