package com.teamflow;

import static org.assertj.core.api.Assertions.*;

import com.sun.net.httpserver.HttpServer;
import com.teamflow.auth.SupabaseClient;
import com.teamflow.common.ApiException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import org.junit.jupiter.api.Test;
import org.springframework.http.HttpMethod;

class SupabaseClientTest {
  @Test
  void confirmationRedirectIsEncodedExactlyOnce() throws Exception {
    var received = new java.util.concurrent.atomic.AtomicReference<String>();
    var provider = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    provider.createContext(
        "/auth/v1/signup",
        exchange -> {
          received.set(exchange.getRequestURI().getRawQuery());
          byte[] body = "{}".getBytes(StandardCharsets.UTF_8);
          exchange.getResponseHeaders().set("Content-Type", "application/json");
          exchange.sendResponseHeaders(200, body.length);
          exchange.getResponseBody().write(body);
          exchange.close();
        });
    provider.start();
    try {
      String redirect = "http://localhost:5173/auth/callback?flow=signup";
      var client =
          new SupabaseClient(
              "http://127.0.0.1:" + provider.getAddress().getPort(), "sb_publishable_test");
      client.request(
          HttpMethod.POST,
          "/signup?redirect_to=" + java.net.URLEncoder.encode(redirect, StandardCharsets.UTF_8),
          java.util.Map.of(),
          null);
      assertThat(
              java.net.URLDecoder.decode(
                  received.get().substring("redirect_to=".length()), StandardCharsets.UTF_8))
          .isEqualTo(redirect);
    } finally {
      provider.stop(0);
    }
  }

  @Test
  void emailQuotaHasSpecificMessageWithoutExposingProviderDetails() throws Exception {
    var response = new java.util.concurrent.atomic.AtomicReference<String>();
    var provider = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    provider.createContext(
        "/auth/v1/otp",
        exchange -> {
          byte[] body = response.get().getBytes(StandardCharsets.UTF_8);
          exchange.getResponseHeaders().set("Content-Type", "application/json");
          exchange.sendResponseHeaders(429, body.length);
          exchange.getResponseBody().write(body);
          exchange.close();
        });
    provider.start();
    try {
      var client =
          new SupabaseClient(
              "http://127.0.0.1:" + provider.getAddress().getPort(), "sb_publishable_test");
      for (String body :
          new String[] {
            "{\"error_code\":\"over_email_send_rate_limit\",\"msg\":\"private-provider-detail\"}",
            "{\"error_code\":\"unknown-private-detail\"}",
            "private-provider-detail",
            "null"
          }) {
        response.set(body);
        String expected =
            body.contains("over_email_send_rate_limit")
                ? "Email sending limit reached. Please wait before requesting another email."
                : "Too many requests. Please wait before trying again.";
        assertThatThrownBy(() -> client.request(HttpMethod.POST, "/otp", java.util.Map.of(), null))
            .isInstanceOfSatisfying(
                ApiException.class, e -> assertThat(e.status().value()).isEqualTo(429))
            .hasMessage(expected)
            .hasMessageNotContaining("private-provider-detail");
      }
    } finally {
      provider.stop(0);
    }
  }

  @Test
  void rejectsPrivateKeysAndUnsafeOriginsWithoutLeakingInputs() {
    for (String key :
        new String[] {"", "sb_secret_private-value", "wrong-key", legacy("service_role")})
      assertThatThrownBy(() -> new SupabaseClient("https://project.supabase.co", key))
          .isInstanceOf(IllegalStateException.class)
          .hasMessageNotContaining("private-value");
    for (String url :
        new String[] {
          "http://remote.example",
          "https://user:private-value@project.supabase.co",
          "https://project.supabase.co?private-value=1",
          "https://project.supabase.co/auth/v1",
          "https://project.supabase.co/#private-value"
        })
      assertThatThrownBy(() -> new SupabaseClient(url, "sb_publishable_test"))
          .isInstanceOf(IllegalStateException.class)
          .hasMessageNotContaining("private-value");
    assertThat(new SupabaseClient("https://project.supabase.co/", legacy("anon")).issuer())
        .isEqualTo("https://project.supabase.co/auth/v1");
  }

  @Test
  void providerErrorsAreSanitizedAndUnavailableFailsClosed() throws Exception {
    var provider = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    provider.createContext(
        "/auth/v1/",
        exchange -> {
          int code =
              Integer.parseInt(exchange.getRequestURI().getPath().substring("/auth/v1/".length()));
          byte[] bytes = "{\"msg\":\"private-provider-detail\"}".getBytes(StandardCharsets.UTF_8);
          exchange.getResponseHeaders().set("Content-Type", "application/json");
          exchange.sendResponseHeaders(code, bytes.length);
          exchange.getResponseBody().write(bytes);
          exchange.close();
        });
    provider.start();
    var client =
        new SupabaseClient(
            "http://127.0.0.1:" + provider.getAddress().getPort(), "sb_publishable_test");
    try {
      for (int code : new int[] {401, 429, 500}) {
        int expected = code == 500 ? 503 : code;
        assertThatThrownBy(() -> client.request(HttpMethod.GET, "/" + code, null, "test-token"))
            .isInstanceOfSatisfying(
                ApiException.class, e -> assertThat(e.status().value()).isEqualTo(expected))
            .hasMessageNotContaining("private-provider-detail")
            .hasMessageNotContaining("test-token");
      }
    } finally {
      provider.stop(0);
    }
    assertThatThrownBy(() -> client.request(HttpMethod.GET, "/user", null, "test-token"))
        .isInstanceOfSatisfying(
            ApiException.class, e -> assertThat(e.status().value()).isEqualTo(503));
  }

  private String legacy(String role) {
    return "eyJhbGciOiJIUzI1NiJ9."
        + Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(("{\"role\":\"" + role + "\"}").getBytes(StandardCharsets.UTF_8))
        + ".test";
  }
}
