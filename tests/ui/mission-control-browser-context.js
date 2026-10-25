// Observe the entire fixture context before newPage, including its initial
// opaque document. Do not suppress errors on real application pages/frames.
module.exports = async function configureContext(context, errors, prefix, seed) {
  context.on('weberror', event => errors.push(prefix + ': ' + event.error().message));
  context.on('console', message => {if (message.type() === 'error') errors.push(prefix + ': ' + message.text());});
  await context.addInitScript(({token, appearance}) => {
    if (window.top !== window) return;
    try {
      localStorage.setItem('cops_session_token', token);
      if (localStorage.getItem('cops-theme') === null) localStorage.setItem('cops-theme', appearance);
    } catch (error) {
      if (location.href !== 'about:blank' || error.name !== 'SecurityError') throw error;
    }
  }, seed);
};
