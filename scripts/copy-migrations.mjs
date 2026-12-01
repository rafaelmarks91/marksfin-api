/* global console */
// Copia as migrações .sql para dist/, ao lado do migrate.js compilado — o tsc só emite .js.
// Assim `npm run db:migrate:prod` roda em produção sem tsx/TypeScript.
import { cpSync, statSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.join(root, 'src', 'database', 'migrations');
const target = path.join(root, 'dist', 'database', 'migrations');

cpSync(source, target, {
  recursive: true,
  filter: (file) => file.endsWith('.sql') || statSync(file).isDirectory(),
});
console.info(`Migrações copiadas para ${path.relative(root, target)}`);
