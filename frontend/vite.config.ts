import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import { defineConfig } from "vitest/config";

// https://vite.dev/config/
const target =
  process.env.TEAMFLOW_API_TARGET ||
  "https://wuysvrufsnwyivqegfab.supabase.co/functions/v1/teamflow-api";
const supabase = target.includes("/functions/v1/");
export default defineConfig({
  plugins: [react(), tailwindcss()],
  server: {
    proxy: {
      "/api/v1": {
        target,
        changeOrigin: true,
        rewrite: supabase
          ? (path) => path.replace(/^\/api\/v1/, "")
          : undefined,
      },
      "/actuator/health": {
        target,
        changeOrigin: true,
        rewrite: supabase ? () => "/health" : undefined,
      },
    },
  },
  test: {
    environment: "jsdom",
    setupFiles: ["./src/test/setup.ts"],
    exclude: ["e2e/**", "node_modules/**"],
    coverage: {
      provider: "v8",
      include: ["src/components/Form.tsx", "src/lib/permissions.ts"],
      thresholds: { lines: 75, functions: 75, branches: 65, statements: 75 },
    },
  },
});
