import { connect } from 'node:net';

// iOS can reclaim a listening socket while suspended without telling Node. Only
// probe after the native client has failed repeatedly. A slow engine, a broken
// WebSocket or a late request after a restart must leave a good listener alone.
export function watchListener(parent, web) {
  let probe;
  function check(message) {
    if (message?.type !== 'dsh-ios/check-listener' || probe) return;
    // dsh-host-webserver keeps its node:http Server on the service. Reuse it
    // with all its routes, upgrade handlers and live work, on the same port.
    const { host, port, server } = web;
    if (host !== '127.0.0.1' || !Number.isInteger(port) || port < 1 || port > 65535 || !server?.listen) return;
    if (message.port !== undefined && message.port !== port) return;
    const socket = probe = connect({ host, port });
    socket.setTimeout(2000, () => socket.destroy());
    socket.once('connect', () => socket.destroy());
    socket.once('close', () => { probe = undefined; });
    socket.once('error', (error) => {
      if (error.code !== 'ECONNREFUSED' || probe !== socket || web.server !== server) return;
      if (web.host !== host || web.port !== port) return;
      // The host already has its own persistent server error handler. Avoid
      // accumulating 'listening' callbacks when a bind fails asynchronously.
      try {
        if (server.listening) server.close();
        server.listen(port, host);
      } catch (err) {
        console.warn('[dsh-ios] listener retry failed', err.code);
      }
    });
  }
  parent?.on('message', check);
  return () => {
    parent?.off('message', check);
    probe?.destroy();
    probe = undefined;
  };
}
