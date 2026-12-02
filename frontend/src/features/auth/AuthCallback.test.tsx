import { StrictMode } from "react";
import { render, screen, waitFor } from "@testing-library/react";
import { BrowserRouter, Outlet } from "react-router-dom";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { User } from "../../types";
import { AppRoutes } from "../../app/App";
import { api, setSession } from "../../services/api";

const state = vi.hoisted(() => ({ user: null as User | null }));
vi.mock("../../services/api", () => ({
  api: vi.fn(),
  bootstrap: vi.fn(),
  setSession: vi.fn((session: { user: User } | null) => {
    state.user = session?.user ?? null;
  }),
  useSession: () => ({ ready: true, user: state.user }),
}));
vi.mock("../../layouts/WorkspaceLayout", () => ({ default: () => <Outlet /> }));
vi.mock("../dashboard/Dashboard", () => ({
  default: () => <p>Dashboard loaded</p>,
}));
vi.mock("./Landing", () => ({ default: () => <p>Public home</p> }));
vi.mock("./AuthPage", () => ({
  default: ({ mode }: { mode: string }) => (
    <p>{mode === "reset-password" ? "Choose a password" : "Auth page"}</p>
  ),
}));
vi.mock("../organizations/Workspaces", () => ({
  default: () => <p>Workspace picker</p>,
}));
const session = {
  accessToken: "test-access",
  user: {
    id: "user",
    email: "person@example.test",
    name: "Person",
    emailVerified: true,
  },
};
beforeEach(() => {
  vi.clearAllMocks();
  state.user = null;
});
afterEach(() => window.history.replaceState(null, "", "/"));
function mount(url: string) {
  window.history.replaceState(null, "", url);
  return render(
    <StrictMode>
      <BrowserRouter>
        <AppRoutes />
      </BrowserRouter>
    </StrictMode>,
  );
}
function success() {
  vi.mocked(api)
    .mockResolvedValueOnce(session)
    .mockResolvedValueOnce({ id: "workspace-id" });
}
it("exchanges a confirmation code once under StrictMode and opens the dashboard", async () => {
  success();
  mount("/auth/callback?code=single-use-code&flow=signup");
  expect(await screen.findByText("Dashboard loaded")).toBeInTheDocument();
  expect(api).toHaveBeenCalledTimes(2);
  expect(api).toHaveBeenNthCalledWith(
    1,
    "/auth/callback",
    "POST",
    { code: "single-use-code", flow: "signup" },
    false,
  );
  expect(api).toHaveBeenNthCalledWith(2, "/organizations/default", "POST");
  expect(setSession).toHaveBeenCalledExactlyOnceWith(session);
  expect(window.location.pathname).toBe("/org/workspace-id/dashboard");
  expect(window.location.href).not.toContain("single-use-code");
});
it("handles a Supabase Site URL fallback at the home page without losing sign-in", async () => {
  success();
  mount("/?code=root-return-code");
  expect(await screen.findByText("Dashboard loaded")).toBeInTheDocument();
  expect(api).toHaveBeenNthCalledWith(
    1,
    "/auth/callback",
    "POST",
    { code: "root-return-code" },
    false,
  );
  expect(screen.queryByText("Public home")).not.toBeInTheDocument();
});
it("takes recovery links at the home page to reset without signing into the dashboard", async () => {
  vi.mocked(api).mockResolvedValue({ recovery: true });
  mount("/?code=recovery-code");
  expect(await screen.findByText("Choose a password")).toBeInTheDocument();
  expect(setSession).not.toHaveBeenCalled();
  expect(api).toHaveBeenCalledTimes(1);
  expect(window.location.search).toBe("?supabase=1");
});
it("shows expired links at the home page instead of silently displaying the landing page", async () => {
  mount(
    "/#error=access_denied&error_code=otp_expired&error_description=private-provider-detail",
  );
  expect(await screen.findByRole("alert")).toHaveTextContent(
    "invalid or expired",
  );
  expect(api).not.toHaveBeenCalled();
  await waitFor(() => expect(window.location.hash).toBe(""));
  expect(screen.queryByText("private-provider-detail")).not.toBeInTheDocument();
});
it("does not accept implicit URL tokens as a replacement for browser-bound PKCE", async () => {
  mount("/#access_token=untrusted-access&refresh_token=untrusted-refresh");
  expect(await screen.findByRole("alert")).toHaveTextContent(
    "invalid or expired",
  );
  expect(api).not.toHaveBeenCalled();
  expect(setSession).not.toHaveBeenCalled();
  await waitFor(() => expect(window.location.hash).toBe(""));
});
it("keeps a successfully verified session when dashboard setup needs a retry", async () => {
  vi.mocked(api)
    .mockResolvedValueOnce(session)
    .mockRejectedValueOnce(new Error("Try again shortly"));
  mount("/auth/callback?code=verified-code&flow=signup");
  expect(await screen.findByRole("alert")).toHaveTextContent(
    "You are signed in",
  );
  expect(
    screen.getByRole("link", { name: "Open your workspaces" }),
  ).toBeInTheDocument();
  expect(setSession).toHaveBeenCalledExactlyOnceWith(session);
});
it("keeps normal visits to the home page on the public landing page", async () => {
  mount("/");
  expect(await screen.findByText("Public home")).toBeInTheDocument();
  expect(api).not.toHaveBeenCalled();
});
