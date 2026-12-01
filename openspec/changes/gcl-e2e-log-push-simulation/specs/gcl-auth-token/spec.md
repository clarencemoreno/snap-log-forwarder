## Purpose

Defines acquisition, caching, and refresh of short-lived (expirable) OAuth2 bearer access tokens used to authenticate GCL `entries:write` requests. Phase 1 uses a simulated token issuer; the same abstraction serves Phase 2 real credentials.

## ADDED Requirements

### Requirement: Expirable Token Acquisition

The application SHALL obtain access tokens from `TOKEN_SOURCE_URL` via an OAuth2-style request and parse the response fields `access_token`, `expires_in` (seconds), and `token_type`. Tokens are by contract short-lived (expected ~3600s in production); the application MUST NOT assume tokens are valid beyond `now + expires_in`.

#### Scenario: Token fetched before first send
- **WHEN** GCL mode sends its first batch
- **THEN** a token request was made to `TOKEN_SOURCE_URL` and its `access_token` appears in the `Authorization: Bearer <token>` header of the `entries:write` request

#### Scenario: Malformed token response handled
- **WHEN** the token endpoint returns invalid JSON or omits `access_token`
- **THEN** the send attempt fails with a configuration/auth error and no `entries:write` request carries a bogus token

### Requirement: Token Caching With Skew

The application SHALL cache the current token until `now >= issued_time + expires_in - TOKEN_TTL_SKEW_SECS` (skew default 60s), reusing it for all sends while valid, and SHALL NOT re-fetch per request.

#### Scenario: Cached token reused across batches
- **WHEN** two batches are sent within the token's validity window
- **THEN** both requests carry the identical Authorization header and exactly one token fetch occurred

#### Scenario: Proactive refresh near expiry
- **WHEN** a send is attempted after the cached token's skewed expiry time has passed
- **THEN** a fresh token is fetched and used, without any 401 being received

### Requirement: Reactive Refresh on 401

If an `entries:write` request returns 401 Unauthorized, the application SHALL refresh the token once and retry the same batch with the new token. If the retried request also returns 401, the batch SHALL be dropped with an auth error (no infinite refresh loop).

#### Scenario: Expired token recovered
- **WHEN** the server rejects the cached token with 401 and the refreshed token is accepted
- **THEN** the batch is delivered successfully with exactly one refresh and total of two `entries:write` attempts

#### Scenario: Persistent auth failure bounded
- **WHEN** the server returns 401 to both the original and refreshed token
- **THEN** at most one refresh is attempted and the batch is dropped

### Requirement: Token Source Abstraction

Token retrieval SHALL be implemented behind a `TokenSource` trait so that Phase 2 (real Google credentials — ADC / metadata server / service account) replaces only the implementation, leaving client and tests unchanged.

#### Scenario: Simulated source used in e2e
- **WHEN** `TOKEN_SOURCE_URL` points to a local fake issuer
- **THEN** the HTTP-backed `TokenSource` issues expiring tokens without any cloud credentials present
