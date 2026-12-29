// cpl-hello: the smallest possible plugin. It draws one line in the chat
// footer and remembers how many times it has drawn.
//
// `render` returns GenUI *source* — the same line-oriented text the model
// emits. The host supplies the `ui … catalog …` header, so a plugin never
// hard-codes a protocol version.

async function render(slot, inputs) {
  var drawn = (await cuplivo.store('get', 'drawn')) || 0;
  drawn = drawn + 1;
  await cuplivo.store('set', 'drawn', drawn);

  return [
    'root = Text(text="Hello from a plugin · drawn ' + drawn + ' times", ',
    '  variant="caption", tone="success")'
  ].join('');
}
