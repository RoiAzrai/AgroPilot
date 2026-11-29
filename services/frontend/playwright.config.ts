import { defineConfig, devices } from "@playwright/test";

// The grower's flow against the real stack: registry on a fresh SQLite copy of the
// seed, weather pointed at the local fake Open-Meteo (weather-service/perf/fake_provider.py),
// the real planner, and the built frontend (`npm run build` first).
// Nothing here can reach Open-Meteo or AWS.
//
// Every setting is passed as an environment variable: process.env wins over each
// service's .env (pydantic-settings) and over .env.local (Next.js), so a developer's
// local files cannot change the run. Dedicated ports, and never an already running server.

const PORTS = { provider: 38100, registry: 38101, weather: 38102, planner: 38103, frontend: 38104 };
const url = (port: number) => `http://127.0.0.1:${port}`;
export const REGISTRY_URL = url(PORTS.registry);

const SERVICES = "..";

// The parent environment, minus anything that could point a service elsewhere.
function baseEnv(): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value === undefined || key === "VIRTUAL_ENV" || key.startsWith("AWS_")) continue;
    env[key] = value;
  }
  return { ...env, UV_PYTHON: "3.12" };
}

const uvicorn = (port: number) =>
  `uv run --locked uvicorn main:app --host 127.0.0.1 --port ${port}`;

const server = {
  reuseExistingServer: false, // throws if a port is taken: never test someone else's server
  gracefulShutdown: { signal: "SIGTERM" as const, timeout: 3000 },
  timeout: 120_000,
  stdout: "pipe" as const,
};

export default defineConfig({
  testDir: "tests",
  fullyParallel: false,
  workers: 1,
  forbidOnly: !!process.env.CI,
  retries: 0,
  reporter: [["list"], ["html", { open: "never" }]],
  use: {
    baseURL: url(PORTS.frontend),
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  projects: [
    { name: "setup", testMatch: /\.setup\.ts$/ },
    {
      name: "chromium",
      use: { ...devices["Desktop Chrome"] },
      dependencies: ["setup"],
    },
  ],
  webServer: [
    {
      ...server,
      name: "fake-open-meteo",
      cwd: `${SERVICES}/weather-service`,
      command: `uv run --locked python perf/fake_provider.py --port ${PORTS.provider}`,
      url: `${url(PORTS.provider)}/calls`,
      env: baseEnv(),
    },
    {
      ...server,
      name: "registry",
      cwd: `${SERVICES}/registry-service`,
      // A fresh database from seed_registry.sh for every run (the seed itself is unchanged).
      command:
        'db="$(mktemp -d)/registry.db" && bash seed_registry.sh "$db" && ' +
        'DATABASE_URL="sqlite:///file:$db?mode=rw&uri=true" ' +
        uvicorn(PORTS.registry),
      url: `${url(PORTS.registry)}/health`,
      env: {
        ...baseEnv(),
        DB_CONNECT_TIMEOUT_SECONDS: "3",
        DB_BUSY_TIMEOUT_SECONDS: "5",
        DB_POOL_TIMEOUT_SECONDS: "5",
        // Required keys, dummy values. No credentials and no instance metadata, so a
        // photo request (none happens in this flow) could not reach AWS either.
        AWS_S3_BUCKET: "e2e-no-such-bucket",
        AWS_REGION: "us-east-1",
        AWS_SHARED_CREDENTIALS_FILE: "/nonexistent/aws-credentials",
        AWS_CONFIG_FILE: "/nonexistent/aws-config",
        AWS_EC2_METADATA_DISABLED: "true",
        S3_CONNECT_TIMEOUT_SECONDS: "1",
        S3_READ_TIMEOUT_SECONDS: "1",
        S3_MAX_ATTEMPTS: "1",
      },
    },
    {
      ...server,
      name: "weather",
      cwd: `${SERVICES}/weather-service`,
      command: uvicorn(PORTS.weather),
      url: `${url(PORTS.weather)}/health`,
      env: {
        ...baseEnv(),
        PROVIDER_BASE_URL: `${url(PORTS.provider)}/v1/forecast`,
        PROVIDER_API_KEY: "",
        PROVIDER_ATTEMPT_TIMEOUT_SECONDS: "1.5",
        PROVIDER_RETRIES: "2",
        PROVIDER_RETRY_BACKOFF_SECONDS: "0.2",
        REFRESH_DEADLINE_SECONDS: "5",
        FORECAST_FRESH_SECONDS: "10800",
        FORECAST_MAX_STALE_SECONDS: "86400",
        FAILURE_PAUSE_SECONDS: "60",
        RETRY_AFTER_SECONDS: "5",
      },
    },
    {
      ...server,
      name: "planner",
      cwd: `${SERVICES}/planner-service`,
      command: uvicorn(PORTS.planner),
      url: `${url(PORTS.planner)}/health`,
      env: {
        ...baseEnv(),
        REGISTRY_URL: url(PORTS.registry),
        WEATHER_URL: url(PORTS.weather),
        REGISTRY_TIMEOUT_SECONDS: "3",
        WEATHER_TIMEOUT_SECONDS: "6",
        MAX_DAILY_RUN_MINUTES: "1440",
        WEATHER_REFRESH_DEADLINE_SECONDS: "5",
        RETRY_AFTER_SECONDS: "5",
        UPSTREAM_MAX_CONNECTIONS: "20",
      },
    },
    {
      ...server,
      name: "frontend",
      command: `npx next start -H 127.0.0.1 -p ${PORTS.frontend}`,
      url: url(PORTS.frontend),
      env: {
        ...baseEnv(),
        NEXT_TELEMETRY_DISABLED: "1",
        REGISTRY_URL: url(PORTS.registry),
        WEATHER_URL: url(PORTS.weather),
        PLANNER_URL: url(PORTS.planner),
        REGISTRY_TIMEOUT_MS: "5000",
        PLANNER_TIMEOUT_MS: "12000",
        HEALTH_TIMEOUT_MS: "2000",
        PHOTO_TIMEOUT_MS: "45000",
      },
    },
  ],
});
