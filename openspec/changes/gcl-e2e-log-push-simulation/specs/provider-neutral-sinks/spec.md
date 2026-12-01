## Purpose

Defines the provider-neutral sink boundary that allows GCL to be replaced or supplemented by AWS or other providers without changing JSONL ingestion and checkpointing.

## ADDED Requirements

### Requirement: Provider-Neutral Record Delivery

The core SHALL send source records and provenance to a selected sink adapter. The core SHALL own source reading, checkpointing, and retry scheduling; each adapter SHALL own provider authentication/signing, payload mapping, request limits, and response classification.

#### Scenario: GCL adapter owns wire mapping
- **WHEN** the core sends records through the GCL adapter
- **THEN** the adapter maps entries and authentication while the source reader and checkpoint format remain provider-neutral

### Requirement: Explicit Provider Selection

The selected sink SHALL be configured explicitly and validated before delivery. Provider-specific settings SHALL not be conflated; missing or ambiguous settings SHALL produce a sanitized configuration error.

#### Scenario: Unsupported provider is rejected
- **WHEN** a provider value has no implemented adapter
- **THEN** the application exits with a sanitized unsupported-provider error before reading or sending records

### Requirement: Explicit Per-Record Outcomes

Adapters SHALL report accepted, retryable, and permanent outcomes, including partial batch acceptance where a provider supports it. The core SHALL advance only accepted record checkpoints and SHALL keep other records recoverable or apply a documented durable rejection policy.

#### Scenario: Retryable batch leaves checkpoint unchanged
- **WHEN** a sink exhausts bounded retries without accepting a batch
- **THEN** the application reports failure and leaves source offsets unchanged for replay on restart

### Requirement: Environment Credentials

Provider adapters SHALL support documented environment-based credentials. GCP SHALL use an access token or a refresh-capable token source. AWS SHALL use standard AWS credential variables/chain and SigV4. Credential values MUST NOT be logged or persisted. Adding or replacing a sink SHALL NOT require changes to JSONL parsing or checkpoint semantics.

#### Scenario: Adapter replacement
- **WHEN** the selected provider changes while source configuration remains the same
- **THEN** source records and checkpoint behavior remain unchanged while only provider mapping and authentication change
