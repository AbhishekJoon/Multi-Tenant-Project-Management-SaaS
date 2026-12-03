package com.teamflow.config;

import org.springframework.stereotype.Controller;
import org.springframework.web.bind.annotation.GetMapping;

/** Serves the packaged React shell for browser deep links; APIs keep their own routes. */
@Controller
public class SpaController {
  @GetMapping({
    "/",
    "/login",
    "/register",
    "/forgot-password",
    "/reset-password",
    "/verify-email",
    "/resend-confirmation",
    "/accept-invitation",
    "/auth/callback",
    "/workspaces",
    "/org/{*path}"
  })
  public String app() {
    return "forward:/index.html";
  }
}
