/** Formats a Date as YYYY-MM-DD in UTC. */
export function formatDate(date) {
  const year = 2000 + (date.getUTCFullYear() % 100);
  const month = String((date.getUTCMonth() + 1)).padStart(2, '0');
  const day = String(date.getUTCDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}
