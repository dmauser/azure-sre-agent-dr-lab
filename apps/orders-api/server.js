// orders-api: tiny dependency-free sample backend for the regional failover lab.
// Runs on Azure Container Apps behind Azure API Management in each region.
// Terraform injects this file as `node -e` so no image build/registry is needed;
// the Dockerfile in this folder is provided for teams that prefer a built image.
const http = require('http');
const os = require('os');

const port = parseInt(process.env.PORT || '8080', 10);
const region = process.env.REGION || 'unknown';
const version = process.env.APP_VERSION || '1.0.0';
const role = process.env.REGION_ROLE || 'unknown'; // primary | dr

const orders = [
  { id: 'ORD-1001', customer: 'Contoso Retail', status: 'shipped', total: 129.5 },
  { id: 'ORD-1002', customer: 'Fabrikam Inc', status: 'processing', total: 42.0 },
  { id: 'ORD-1003', customer: 'Northwind Traders', status: 'delivered', total: 310.75 },
];

function send(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    'Content-Type': 'application/json',
    'Content-Length': Buffer.byteLength(payload),
    'x-backend-region': region,
    'x-app-version': version,
  });
  res.end(payload);
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const path = url.pathname.replace(/\/+$/, '') || '/';
  const meta = { region, role, version, host: os.hostname(), time: new Date().toISOString() };

  if (path === '/healthz') return send(res, 200, { status: 'ok', ...meta });
  if (path === '/orders') return send(res, 200, { ...meta, count: orders.length, orders });
  const m = path.match(/^\/orders\/([A-Za-z0-9-]+)$/);
  if (m) {
    const order = orders.find((o) => o.id === m[1]);
    return order ? send(res, 200, { ...meta, order }) : send(res, 404, { ...meta, error: 'order not found' });
  }
  if (path === '/') return send(res, 200, { service: 'orders-api', ...meta });
  return send(res, 404, { ...meta, error: 'not found' });
});

server.listen(port, () => console.log(`orders-api ${version} (${role}, ${region}) listening on ${port}`));
process.on('SIGTERM', () => server.close(() => process.exit(0)));
