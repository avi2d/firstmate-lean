const { board, projectTask } = require('./store.cjs');

function candidates(book, now) {
  const ids = [];
  for (const ticket of book.tickets.values()) {
    if (ticket.archived) continue;
    const task = projectTask(ticket, book.tickets, now);
    if (task.state === 'queued' && !task.blocked && !task.held) ids.push(task.id);
  }
  return ids.join('\n');
}

try {
  const [root, mode] = process.argv.slice(2);
  if (mode !== 'candidates') throw new Error('expected candidates');
  console.log(candidates(board(root), new Date().toISOString()));
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
