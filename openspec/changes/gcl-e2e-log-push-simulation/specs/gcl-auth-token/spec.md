## Purpose

Defines GCP authentication for the GCL sink. Credentials are supplied through environment configuration or a replaceable token source; the fake issuer exists only for offline simulation. AWS authentication is provider-specific SigV4 and is not part of this bearer-token contract.

## ADDED Requirements

### Requirement: Environment Credential Handling

GCP mode SHALL use a dedicated authentication adapter that supports `GCP_ACCESS_TOKEN`, `SNAP_LOG_FORWARDER_CREDENTIAL`, `GOOGLE_APPLICATION_CREDENTIALS` as a compatibility alias, `TOKEN_SOURCE_URL`, and the GCE metadata server. Credential selection SHALL be deterministic: `GCP_ACCESS_TOKEN`, then `SNAP_LOG_FORWARDER_CREDENTIAL`, then `GOOGLE_APPLICATION_CREDENTIALS`, then `TOKEN_SOURCE_URL`, then the metadata server (including an optional metadata URL override for controlled environments/tests). Credential values MUST NOT appear in logs, errors, checkpoints, or test output. A static environment token SHALL NOT be assumed to refresh itself; its expiry/rotation behavior MUST be documented and validated before live use.

`SNAP_LOG_FORWARDER_CREDENTIAL` and its compatibility alias SHALL accept a path to service-account or authorized-user ADC JSON, or the raw JSON value. For service-account credentials, the adapter SHALL sign an RS256 JWT assertion for the Logging write scope and exchange it at the configured `token_uri` (defaulting to Google's OAuth token endpoint). For authorized-user credentials, the adapter SHALL exchange the stored refresh token, client ID, and client secret at `token_uri`. The adapter SHALL cache returned access tokens only until their skew-adjusted expiry and refresh them before expiry. On GCE, the adapter SHALL request a token from the instance metadata server using a bodyless `GET` with `Metadata-Flavor: Google` and SHALL use the returned `expires_in` to refresh before expiry.

#### Scenario: Environment token attached safely
- **WHEN** GCP mode sends a request with `GCP_ACCESS_TOKEN` configured
- **THEN** it sends `Authorization: Bearer <token>` and does not disclose the token through diagnostics

#### Scenario: Missing credential rejected
- **WHEN** GCP mode has neither a usable environment token nor a configured token source
- **THEN** startup or the first send fails with a sanitized authentication/configuration error and sends no unauthenticated request

#### Scenario: Service-account credentials mint and refresh token

- **WHEN** `SNAP_LOG_FORWARDER_CREDENTIAL` contains a service-account JSON path or raw JSON and no higher-priority credential is configured
- **THEN** the adapter signs an RS256 JWT assertion, exchanges it for a bearer token, and refreshes it before expiry without exposing key material

#### Scenario: User ADC credentials refresh token

- **WHEN** `SNAP_LOG_FORWARDER_CREDENTIAL` contains authorized-user ADC JSON created by `gcloud auth application-default login`
- **THEN** the adapter exchanges its refresh token for a bearer token and refreshes it before expiry without exposing credential values

#### Scenario: GCE metadata credentials

- **WHEN** no higher-priority credential is configured on a GCE VM
- **THEN** the adapter sends a bodyless `GET` with the required `Metadata-Flavor: Google` header and refreshes the returned bearer token before expiry

#### Scenario: OAuth exchanges preserve their method

- **WHEN** service-account, authorized-user, or token-broker credentials are configured
- **THEN** the adapter retains their existing `POST` method and request payload

### Requirement: Expirable Token Source

A refresh-capable token source SHALL parse `access_token`, `expires_in`, and `token_type`, cache only until skew-adjusted expiry, and refresh before use when expired or expiring. The simulated source is an HTTP fake issuer used only in tests.

#### Scenario: Cached token reused
- **WHEN** multiple requests occur within the token validity window
- **THEN** the same token is reused without a fetch for each request

#### Scenario: Proactive refresh
- **WHEN** a send occurs after skew-adjusted expiry
- **THEN** a fresh token is acquired before sending

### Requirement: Bounded Reactive Refresh

On GCL 401, the adapter SHALL invalidate the cached token, acquire one fresh token, and retry the same batch once. A second 401 SHALL produce a sanitized permanent auth failure; no unbounded refresh loop is allowed.

#### Scenario: Expired token recovered
- **WHEN** the server rejects a token and accepts the refreshed token
- **THEN** the same batch is accepted after exactly one refresh and one retry

#### Scenario: Persistent auth failure bounded
- **WHEN** the server rejects both the original and refreshed tokens
- **THEN** at most one refresh occurs and the batch is surfaced as permanently rejected without advancing its checkpoint

### Requirement: Provider-Specific Credentials

The AWS adapter SHALL read `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`, and `AWS_REGION` from the environment or supported AWS credential chain, and SHALL sign requests using SigV4. It MUST NOT treat AWS credentials as a GCP-style bearer token.

#### Scenario: AWS credentials remain private
- **WHEN** AWS mode signs a request
- **THEN** credentials are used only for signing and never logged or persisted in checkpoints

### Requirement: Simulated Token Issuer

Offline tests MAY configure `TOKEN_SOURCE_URL` to a local fake issuer returning OAuth-style expiring tokens. Normal test runs SHALL require no real cloud credentials and SHALL make no cloud network calls.

#### Scenario: Simulated token refresh
- **WHEN** the local test token expires or the mock returns 401
- **THEN** refresh and bounded retry behavior can be verified without external credentials
