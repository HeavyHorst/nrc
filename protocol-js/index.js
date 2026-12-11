// Public Node entry point. The browser loads these same classic modules in order.
module.exports = {
  Opcode: require('./opcodes.js'),
  records: require('./protocol.js'),
  frames: require('./frames.js'),
  retained: require('./retained-messages.js'),
  chat: require('./chat-requests.js'),
  tasks: require('./task-requests.js'),
  assets: require('./asset-requests.js'),
  graph: require('./graph-requests.js'),
  transactions: require('./transaction-requests.js'),
  workspace: require('./workspace-requests.js'),
};
