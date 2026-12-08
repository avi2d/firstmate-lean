const { board, projectTask } = require('./store.cjs');
const { show } = require('./output.cjs');

const { tickets } = board(process.argv[2]);
const now = new Date().toISOString();
const rows = Object.create(null);
for (const [id, ticket] of tickets) {
  if (!ticket.archived) rows[id] = show(projectTask(ticket, tickets, now), true, '--full').join('\n');
}
console.log(JSON.stringify(rows));
