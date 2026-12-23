FROM node:22-slim AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund

FROM node:22-slim AS builder
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1
COPY --from=deps /app/node_modules ./node_modules
COPY . .
# public/ is optional in Next.js; create it so the COPY below never fails.
RUN mkdir -p public
# src/lib/config.ts validates these at build time. They are placeholders for this
# command only: the real values are read when the container starts.
RUN REGISTRY_URL=http://build.invalid \
    WEATHER_URL=http://build.invalid \
    PLANNER_URL=http://build.invalid \
    REGISTRY_TIMEOUT_MS=1 \
    PLANNER_TIMEOUT_MS=1 \
    HEALTH_TIMEOUT_MS=1 \
    PHOTO_TIMEOUT_MS=1 \
    npm run build

FROM node:22-slim
WORKDIR /app
# HOSTNAME: server.js listens on it, and Docker would set it to the container id.
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1 HOSTNAME=0.0.0.0 PORT=3000
# The standalone output leaves out public/ and .next/static, so they are copied too.
COPY --from=builder --chown=node:node /app/.next/standalone ./
COPY --from=builder --chown=node:node /app/.next/static ./.next/static
COPY --from=builder --chown=node:node /app/public ./public
USER node
EXPOSE 3000
CMD ["node", "server.js"]
