// What the cloud browser (Swift) calls in Kagami's Rust side; see
// src/cloud_browser.rs for the requests and replies.
#pragma once

/// Answer a JSON request (`{"op": ...}`) with `{"ok": ...}` or
/// `{"error": "..."}`. Free the reply with `kagami_host_free`.
char *_Nullable kagami_host_call(const char *_Nonnull request);

/// Free a reply from `kagami_host_call`.
void kagami_host_free(char *_Nullable reply);
