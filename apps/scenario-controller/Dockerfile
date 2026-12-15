# Scenario Controller image. Built in the cloud by scripts/deploy-controller.ps1 with
# `az acr build` from the staged package in .build/controller:
#   package.json + package-lock.json   backend runtime dependencies
#   dist/                              compiled backend (backend/dist)
#   public/                            built React console (frontend/dist)
FROM mcr.microsoft.com/azurelinux/base/nodejs:20
WORKDIR /app
COPY package.json package-lock.json* ./
RUN npm install --omit=dev --no-audit --no-fund && npm cache clean --force
COPY dist ./dist
COPY public ./public
ENV NODE_ENV=production PORT=80
EXPOSE 80
CMD ["node", "dist/index.js"]
