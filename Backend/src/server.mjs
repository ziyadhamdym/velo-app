import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { openMetadataDatabase } from './db.mjs';
import { createVeloApp } from './app.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.VELO_PORT || 8787);
const HOST = process.env.VELO_HOST || '127.0.0.1';
const DB_PATH = process.env.VELO_DB_PATH || path.resolve(__dirname, '../data/velo-metadata.sqlite');

const db = openMetadataDatabase(DB_PATH);
const app = createVeloApp(db);

const server = http.createServer((req, res) => {
  const chunks = [];
  let totalBytes = 0;
  let aborted = false;

  req.on('data', (chunk) => {
    totalBytes += chunk.length;
    // Hard socket-level cutoff at 128 KiB so large accidental/abusive uploads cannot buffer in RAM
    if (totalBytes > 128 * 1024) {
      aborted = true;
      res.writeHead(413, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'PAYLOAD_TOO_LARGE', message: 'Metadata service rejects large binary uploads.' }));
      req.destroy();
      return;
    }
    chunks.push(chunk);
  });

  req.on('end', async () => {
    if (aborted) return;
    const rawBody = Buffer.concat(chunks);
    const result = await app.handleRequest({
      method: req.method || 'GET',
      url: req.url || '/',
      headers: req.headers,
      rawBody,
      clientIp: req.socket.remoteAddress || '127.0.0.1',
    });
    res.writeHead(result.statusCode, result.headers);
    res.end(result.body);
  });
});

server.listen(PORT, HOST, () => {
  console.log(JSON.stringify({
    service: 'velo-sharing-backend',
    listen: `http://${HOST}:${PORT}`,
    harness: `http://${HOST}:${PORT}/harness.html`,
    videoStorage: 'disabled',
  }));
});
