package com.teamflow;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.teamflow.config.SecurityConfig;
import com.teamflow.config.SpaController;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.WebMvcTest;
import org.springframework.context.annotation.Import;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MockMvc;

@WebMvcTest(SpaController.class)
@Import(SecurityConfig.class)
class ProductionWebTest {
  @Autowired MockMvc mvc;
  @MockitoBean JdbcClient db;

  @Test
  void browserDeepLinksLoadTheShellWhileBusinessApisRemainProtected() throws Exception {
    for (String path :
        new String[] {
          "/",
          "/login",
          "/auth/callback?flow=signup&code=test-code",
          "/reset-password?supabase=1",
          "/workspaces",
          "/org/example/projects/example"
        }) {
      mvc.perform(get(path)).andExpect(status().isOk()).andExpect(forwardedUrl("/index.html"));
    }
    mvc.perform(get("/api/v1/organizations")).andExpect(status().isUnauthorized());
    mvc.perform(get("/api/v1/organizations/example/tasks")).andExpect(status().isUnauthorized());
    // Missing assets stay 404 rather than becoming an HTML shell or a login response.
    mvc.perform(get("/assets/missing.js")).andExpect(status().isNotFound());
  }
}
