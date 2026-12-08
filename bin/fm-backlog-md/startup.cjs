const { board, projectTask } = require('./store.cjs');

const { listingTasks, describeTasks, ready } = require('./cli.cjs');

function digest(book, now, inFlightFields, fields) {
  const tasks = listingTasks(book, ticket => projectTask(ticket, book.tickets, now), true);
  return JSON.stringify({
    inFlight: describeTasks(tasks, { state: 'in_flight', fields: inFlightFields }),
    held: describeTasks(tasks, { state: 'held', fields }),
    blocked: describeTasks(tasks, { state: 'queued', blocked: true, fields }),
    ready: ready(tasks, {}),
  });
}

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
  const [root, mode, ...fields] = process.argv.slice(2);
  const book = board(root);
  const now = new Date().toISOString();
  if (mode === 'candidates') console.log(candidates(book, now));
  else if (mode === 'digest') console.log(digest(book, now, ...fields));
  else throw new Error('expected candidates or digest');
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
