# orders-api (sample backend)

A dependency-free Node.js service that returns sample orders plus **which region and version served the request**. That is what makes failover visible.

| Path | Returns |
|---|---|
| `GET /orders` | orders + `region`, `role` (primary/dr), `version`, `host` |
| `GET /orders/{id}` | one order |
| `GET /healthz` | `{status:"ok", region, ...}` |

Environment: `REGION`, `REGION_ROLE`, `APP_VERSION`, `PORT` (default 8080).

It is published through API Management as `https://api.contoso.internal/orders-api/...`. APIM validates an Entra ID token with the app role `Orders.Read` and adds the response header `x-apim-region`.

## Run locally

```powershell
$env:REGION='local'; node server.js
curl http://localhost:8080/orders
```

## How the lab runs it

`infra/terraform/aca.tf` passes this file to `node -e` on the public `mcr.microsoft.com/azurelinux/base/nodejs` image, so no build or registry is needed. Use the `Dockerfile` if you want a real image.
