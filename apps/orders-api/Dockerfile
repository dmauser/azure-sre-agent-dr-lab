# Optional: the lab runs server.js on the public Azure Linux Node.js image with `node -e`.
# Build this if you prefer a registry image:  az acr build -r <acr> -t orders-api:1.0.0 .
FROM mcr.microsoft.com/azurelinux/base/nodejs:24.23
WORKDIR /app
COPY server.js .
ENV PORT=8080
EXPOSE 8080
USER 1000
CMD ["node", "server.js"]
