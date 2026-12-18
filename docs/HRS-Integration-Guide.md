# Hearing Recordings Service (HRS) — Integration Guide

> **Audience:** Teams integrating with HRS
> **Services covered:** `em-hrs-ingestor` and `em-hrs-api`
> **Repos:** [em-hrs-api](https://github.com/hmcts/em-hrs-api) · [em-hrs-ingestor](https://github.com/hmcts/em-hrs-ingestor)
> **Last updated:** December 2026

---

## 1. System Overview

HRS consists of two services:

| Service | Repo | Role |
|---|---|---|
| **em-hrs-ingestor** | [github.com/hmcts/em-hrs-ingestor](https://github.com/hmcts/em-hrs-ingestor) | Cron job (runs every **30 minutes** in production) that polls the CVP Azure Blob Storage, compares what it finds against HRS, and submits new recording segments to em-hrs-api. It never exposes a public HTTP API. |
| **em-hrs-api** | [github.com/hmcts/em-hrs-api](https://github.com/hmcts/em-hrs-api) | The main API. Receives ingestion requests from the ingestor, creates/manages CCD cases, stores recording metadata in PostgreSQL, and serves recording files to authorised callers. |

The ingestion flow is:

```
CVP Blob Storage
      │  (ingestor polls, parses filenames, posts metadata)
      ▼
em-hrs-ingestor ──POST /segments──► em-hrs-api ──► PostgreSQL + HRS Blob Storage
                                                         │
                                              CCD case created/updated
                                                         │
                                              User shares via CCD callback
                                                         │
                                              Authorised caller ──GET /hearing-recordings/...──► streamed MP4
```

The full solution flow (including the VHO/caseworker search-and-share journey and the sharee download path) is shown below:

![HRS solution flow — tactical](HRS_flow_diagram.png)

---

## 2. Public API Endpoints (em-hrs-api)

Base URL pattern (internal DNS):
- **AAT:** `http://em-hrs-api-aat.service.core-compute-aat.internal`
- **Production:** `http://em-hrs-api-prod.service.core-compute-prod.internal`

A Swagger UI is available at `/swagger-ui/index.html` — e.g. `http://em-hrs-api-prod.service.core-compute-prod.internal/swagger-ui/index.html` (no auth required — the path is excluded from all security filters via `webSecurityCustomizer`).

### 2.1 Ingestion Endpoints (used by `em-hrs-ingestor` only)

| Method | Path | Auth | Description |
|---|---|---|---|
| `GET` | `/folders/{name}` | S2S + IDAM | Returns list of filenames already ingested under a named folder. Used by the ingestor to avoid re-ingesting. |
| `POST` | `/segments` | S2S + IDAM | Submits a new recording segment for ingestion. Accepted asynchronously (returns `202`). Returns `429` if the ingestion queue (capacity 1,000) is full. |

**These endpoints are not intended for external callers.** They are used exclusively by `em-hrs-ingestor` (S2S name: `em_hrs_ingestor`).

### 2.2 Download Endpoints (used by caseworkers / integrating services)

All download endpoints require **both** an S2S token and an IDAM JWT (see Section 3).

| Method | Path | Auth | Description |
|---|---|---|---|
| `GET` | `/hearing-recordings/{recordingId}/segments/{segmentNo}` | S2S + IDAM | Download a segment by its zero-based index. Requires `caseworker-hrs-searcher` or `caseworker-hrs` IDAM role. |
| `GET` | `/hearing-recordings/{recordingId}/file/{fileName}` | S2S + IDAM | Download a segment by filename (no folder prefix). Same role requirement. |
| `GET` | `/hearing-recordings/{recordingId}/file/{folderName}/{fileName}` | S2S + IDAM | Download a segment by folder + filename. Same role requirement. |
| `GET` | `/hearing-recordings/{recordingId}/segments/{segmentNo}/sharee` | S2S + IDAM | Download for a sharee (user who was shared the recording via CCD callback). Access time-limited to 72 hours by default. |
| `GET` | `/hearing-recordings/{recordingId}/file/{fileName}/sharee` | S2S + IDAM | Sharee download by filename. |
| `GET` | `/hearing-recordings/{recordingId}/file/{folderName}/{fileName}/sharee` | S2S + IDAM | Sharee download by folder + filename. |

**Key point:** The `{recordingId}` is the internal HRS UUID, not the CCD case ID. Callers will need a way to discover it (see Section 4).

### 2.3 Sharing / Access Grant Endpoint (used by CCD)

| Method | Path | Auth | Description |
|---|---|---|---|
| `POST` | `/sharees` | S2S + IDAM | CCD callback — grants a named user (by email) time-limited download access to the recordings associated with a CCD case. Currently called only from CCD. |

### 2.4 Case Deletion Endpoint (used by `ccd_case_disposer`)

| Method | Path | Auth | Description |
|---|---|---|---|
| `DELETE` | `/delete` | S2S (double-whitelisted) + IDAM | Deletes all HRS data and blobs for a list of CCD case IDs. **Disabled in production** (`DELETE_CASE_ENDPOINT_ENABLED=false`). Subject to a secondary S2S whitelist — see Section 3.2. |

> **Note:** Even if the endpoint were enabled, it is double-gated: the global S2S filter runs first, then `DeleteRequestInterceptor` re-validates `ServiceAuthorization` against a narrower secondary whitelist before the controller is invoked.

### 2.5 Internal / Operational Endpoints (not for external use)

| Method | Path | Auth | Description |
|---|---|---|---|
| `GET` | `/report` | Signed API key | Returns a storage report. Hidden from Swagger. |
| `GET` | `/report/hrs/{source}/{blobName}` | Signed API key | Finds a specific blob. Hidden from Swagger. |
| `GET` | `/health`, `/health/liveness`, `/health/readiness` | None | Spring Boot actuator. |
| `GET` | `/` | None | Welcome / Azure "Always On" probe. |

---

## 3. Authentication

### 3.1 Mechanism

HRS uses a **dual-token model** on all endpoints that serve recordings:

| Token | Header | Purpose |
|---|---|---|
| **S2S (Service-to-Service)** | `ServiceAuthorization: Bearer <token>` | Proves the calling *service* is trusted. Generated by RIPE/Service Auth Provider (TOTP-based). |
| **IDAM (OAuth2 JWT)** | `Authorization: Bearer <token>` | Proves *who the user is* and what IDAM roles they hold. |

The S2S filter runs first and will reject the request (`403`) if the calling service is not in the whitelist. The IDAM JWT is then validated for the OIDC issuer and checked for allowed roles.

### 3.2 S2S Whitelisting — Two Layers

There are **two independent S2S whitelists** in em-hrs-api.

#### Layer 1 — Global S2S filter (applies to ALL authenticated endpoints)

Configured via `idam.s2s-authorised.services` (`S2S_NAMES_WHITELIST` env var). Any service not in this list is rejected with `403` before reaching any controller. This is the only S2S gate for every endpoint **except** `/delete`.

```
ccd_gw, em_gw, em_hrs_ingestor, xui_webapp, ccd, ccd_data, ccd_case_disposer
```

A new integrating service's name must be added here.

#### Layer 2 — `DeleteRequestInterceptor` (applies to `DELETE /delete` only)

Configured via `authorisation.deleteCase.s2s-names-whitelist` (`DELETE_CASE_S2S_WHITELIST` env var). Implemented as a Spring `HandlerInterceptor` registered only on the `/delete` path. It re-extracts and re-validates the `ServiceAuthorization` header **after** Layer 1 has already passed. If the calling service is not in this narrower list, it throws `UnauthorisedServiceException` → `403 Forbidden`.

```
ccd_case_disposer, em_gw
```

No other endpoint has a secondary per-endpoint S2S whitelist.

### 3.3 IDAM Role Requirements

For the standard (non-sharee) download endpoints, the authenticated user's IDAM JWT must include at least one of:

| Role | Description |
|---|---|
| `caseworker-hrs-searcher` | Read-only access to HRS recordings |
| `caseworker-hrs` | Full caseworker HRS access |

For server-to-server use, an integrating service would need a **dedicated IDAM system user** assigned the `caseworker-hrs-searcher` role, whose token the service obtains via a client credentials or resource owner password flow.

### 3.4 Onboarding Checklist for a New Service

1. **Register a new S2S microservice** via the HMCTS S2S onboarding process. You will receive a service name (e.g. `your_service`) and a TOTP secret.
2. **Request HRS to add your service name** to the `S2S_NAMES_WHITELIST` environment variable on `em-hrs-api` (a config change + deployment).
3. **Create an IDAM system user** for your service, assigned the `caseworker-hrs-searcher` role. This user's credentials are used by the service to obtain a JWT token for the `Authorization` header.
4. **Obtain the `recordingId`** (HRS internal UUID) for a given hearing — see Section 4.

---

## 4. Metadata: What Is Stored and How to Find a Recording

### 4.1 Recording Metadata Fields

The following metadata is stored per **recording** (one recording may have multiple segments):

| Field | Type | Source | Notes |
|---|---|---|---|
| `caseRef` | String | Parsed from CVP filename | The court case reference (e.g. `HU-02785-2020`, `GN00NT095`) |
| `jurisdictionCode` | String | — | **Not populated / not used.** The ingestor does not parse or send it. |
| `serviceCode` | String | Parsed from CVP filename | Court service code — 3 letters + 1 digit at the start of the filename (e.g. `AAA1`, `ABC2`) |
| `hearingLocationCode` | String | Parsed from CVP filename | Court location code (e.g. `372`, `266`) |
| `hearingRoomRef` | String | Parsed from CVP filename / folder | Audio stream room number |
| `hearingSource` | String | Ingestor | Always `CVP` for current recordings |
| `recordingRef` | String | Parsed from CVP filename | Unique recording reference (filename without segment/extension) |
| `ccdCaseId` | Long | Created by em-hrs-api in CCD | CCD internal numeric ID; unique per recording |
| `folder` | String | Azure Blob folder | e.g. `audiostream123` |
| `createdOn` | LocalDateTime | Auto | When the HRS record was created |
| `ttl` | LocalDate | Config | Default retention 20 years |

Per **segment**:

| Field | Type | Notes |
|---|---|---|
| `filename` | String | Full path in blob storage, e.g. `audiostream123/AAA1-0372-HU-02785-2020_2020-07-16-10.07.31.680-UTC_0.mp4` |
| `fileExtension` | String | e.g. `mp4` |
| `fileSizeMb` | Long | **Misleading name — the value is the blob size in bytes**, not MB |
| `fileMd5Checksum` | String | MD5 of the blob |
| `recordingLengthMins` | Integer | **Never populated** — the ingestor does not send it, the column is always `null` |
| `recordingSegment` | Integer | Segment index (0-based) |
| `mimeType` | String | Detected server-side by Apache Tika from the first 2 MB of blob content (not from blob metadata) |
| `interpreter` | String | **Not populated / not used.** The ingestor does not parse or send it. |

### 4.2 Filename Format (CVP)

CVP filenames encode metadata and are parsed by the ingestor at ingestion time. Examples:

| Format | Example | Covers |
|---|---|---|
| Civil & Family / RCJ with location | `AAA1-0372-HU-02785-2020_2020-07-16-10.07.31.680-UTC_0` | Civil, Family, Royal Courts of Justice |
| Tribunals / RCJ without location | `AAA1-HU-01234-2018_2020-09-19-10.50.20.150-UTC_12` | Tribunals, some RCJ rooms |
| Minimal fallback | `CASEREF_2020-07-16-10.07.31.680-UTC_0` | Edge cases |

The parsed fields are: **service code**, **location code**, **case ID/reference**, **recording date/time** (with timezone), **segment number**.

> **Note:** The CVP filename format is expected to change — a different naming format will be used in future, and the ingestor's parser will be updated accordingly. Treat the formats above as the current convention, not a stable contract.

### 4.3 Searching / Looking Up Recordings

**HRS does not expose a search REST endpoint.** There is no `/search` or `/hearing-recordings?caseRef=...` route. Of the stored fields, the only lookup keys reachable via existing endpoints are `recordingId` (UUID, via CCD) and `folder` + `filename` — `caseRef`, `hearingLocationCode`, and `serviceCode` are stored but cannot be queried over HTTP.

The intended lookup flow via CCD is:
1. A user opens a CCD case in XUI.
2. CCD displays hearing recordings linked to that `ccdCaseId`.
3. The user shares the recording (calls `POST /sharees`), which grants time-limited access.
4. The sharee downloads via the sharee endpoints.

**For server-to-server access**, the most viable paths are:
- **Path A — via CCD:** Retrieve the HRS `recordingId` (UUID) from CCD case data, then call the download endpoint with a system user that has `caseworker-hrs-searcher`.
- **Path B — via folder:** If you know the folder name (`audiostream{roomNumber}`), call `GET /folders/{name}` (S2S + IDAM, like all other authenticated endpoints) to list filenames, then construct the download URL using the filename and a `recordingId` obtained from CCD.

### 4.4 CCD Case Data

Recordings are stored in CCD under jurisdiction `HRS`, case type `HearingRecordings`. em-hrs-api creates a case via the `createCase` event — an example payload is shown below. Field-name mapping notes:

- HRS `caseRef` is stored in CCD as **`recordingReference`**.
- `fileSize` is converted **bytes → MB** before being sent to CCD (unlike the `fileSizeMb` column in the HRS DB, which holds bytes).
- `document_url` / `document_binary_url` point back at the **em-hrs-api download endpoint**, not blob storage — so XUI streams through HRS.
- `recipientEmailAddress` is **not populated by HRS** — it is set in XUI when a caseworker shares, and HRS reads it during `POST /sharees`.
- `caseAccessCategory` (e.g. `HRS:PR`) is part of **new development in progress** — it supports CCD role-based access control, intended to replace the current IDAM-role-based checks.

Example `createCase` payload sent to CCD (raw wire format — each field is wrapped in `_value`/`_children`):

```json
{
  "event": {
    "id": "createCase"
  },
  "data": {
    "_children": {
      "hearingSource": {
        "_value": "CVP"
      },
      "hearingRoomRef": {
        "_value": "London"
      },
      "recordingDate": {
        "_value": "2020-11-04"
      },
      "recordingTimeOfDay": {
        "_value": "PM"
      },
      "serviceCode": {
        "_value": "PROBATE"
      },
      "jurisdictionCode": {
        "_value": "HRS"
      },
      "courtLocationCode": {
        "_value": "0123"
      },
      "recordingReference": {
        "_value": "FUNCTEST_2026-11-17---17-11-29---766"
      },
      "recipientEmailAddress": {},
      "recordingFiles": {
        "_children": [
          {
            "_children": {
              "value": {
                "_children": {
                  "documentLink": {
                    "_children": {
                      "document_url": {
                        "_value": "https://em-hrs-api-pr-3317.preview.platform.hmcts.net/hearing-recordings/0ea979b4-a7ba-493f-9e10-f86a8b9a70f3/file/audiostream20261117/HRS-0123-FUNCTEST_2026-11-17---17-11-29---766_2020-11-04-14.56.32.819-UTC_0.mp4"
                      },
                      "document_binary_url": {
                        "_value": "https://em-hrs-api-pr-3317.preview.platform.hmcts.net/hearing-recordings/0ea979b4-a7ba-493f-9e10-f86a8b9a70f3/file/audiostream20261117/HRS-0123-FUNCTEST_2026-11-17---17-11-29---766_2020-11-04-14.56.32.819-UTC_0.mp4"
                      },
                      "document_filename": {
                        "_value": "audiostream20261117/HRS-0123-FUNCTEST_2026-11-17---17-11-29---766_2020-11-04-14.56.32.819-UTC_0.mp4"
                      }
                    },
                    "_nodeFactory": {}
                  },
                  "segmentNo": {
                    "_value": "0"
                  },
                  "fileSize": {
                    "_value": "191.425671"
                  }
                },
                "_nodeFactory": {}
              }
            },
            "_nodeFactory": {}
          }
        ],
        "_nodeFactory": {}
      },
      "caseAccessCategory": {
        "_value": "HRS:PR"
      },
      "TTL": {
        "_children": {
          "Suspended": {
            "_value": "No"
          },
          "SystemTTL": {
            "_value": "2040-11-04"
          },
          "OverrideTTL": {}
        },
        "_nodeFactory": {}
      }
    },
    "_nodeFactory": {}
  },
  "eventToken": "eyJhbGciOiJIUzI1NiJ9..,xxxx",
  "ignoreWarning": false
}
```

---

## 5. Recording Retrieval — Streaming

### 5.1 Mechanism

HRS serves recordings via **direct HTTP streaming** — not signed URLs. The API proxies bytes from Azure Blob Storage directly to the HTTP response:

- **HTTP Range requests are supported** (`Range: bytes=X-Y`), so a media player or video platform can request partial content (`206 Partial Content`) without downloading the whole file.
- `Accept-Ranges: bytes` is set on all responses.
- `Content-Disposition: attachment; filename={filename}` and `Content-Type` are set on the response.

This model suits server-to-server use: an integrating service requests the recording URL with valid tokens, and the data streams directly to whatever storage or playback pipeline it manages — end users never need to download anything.

### 5.2 File Format and Sizes

| Property | Value |
|---|---|
| **Container format** | MP4 (`.mp4`) — set by CVP |
| **Source** | CVP (Crown Court Video Platform) Azure Blob Storage |
| **Segments** | Long hearings are split into multiple segments. Each segment is a separate file. |
| **File sizes** | Stored as `fileSizeMb` (Long) — the value is in **bytes** (misleading column name). Typical CVP recordings range from tens of MB (short hearings) to several hundred MB per segment for all-day hearings. No hard cap is enforced by HRS itself. |
| **Recording length** | `recordingLengthMins` column exists per segment but is **never populated** (always `null`). |

### 5.3 Retrieval Pattern (Server-to-Server)

```
Integrating Service
  1. Obtain S2S token (from rpe-service-auth-provider using your TOTP secret)
  2. Obtain IDAM JWT for your service system user (caseworker-hrs-searcher role)
  3. Look up recordingId from CCD case data
  4. GET /hearing-recordings/{recordingId}/segments/0
       Authorization: Bearer <idam-jwt>
       ServiceAuthorization: Bearer <s2s-token>
  5. Stream response body → store / pass to playback system
  6. Repeat for segment 1, 2, ... until no more segments exist
```

The download endpoints do not return a redirect or a pre-signed blob URL — the HRS API itself is the streaming origin.

---

## 6. Rate Limits and Load Considerations

### 6.1 Ingestion Queue Back-Pressure

The `/segments` ingestion endpoint is protected by an in-memory queue with a **capacity of 1,000 items**. When full, `POST /segments` returns `429 Too Many Requests`. This only affects the ingestor and is not relevant to download callers.

### 6.2 Download Load

There is currently **no explicit rate limiting** on the download endpoints beyond what the underlying infrastructure imposes. Load considerations:

- Each download request holds capacity for the duration of the stream. Large files (hundreds of MB) can take seconds to minutes depending on the network path.
- The API is deployed with multiple replicas (typically 4 in production). CCD/XUI is currently the primary download caller.
- Services adding bulk download workloads (e.g. automated processing of large volumes of hearings) **should be discussed with the HRS team** before going live, to assess whether horizontal scaling or throttling is needed.

### 6.3 Ingestor Limits and Schedule

The ingestor is a **Kubernetes cron job that runs every 30 minutes in production** (no always-on service). Per run it processes up to **250 new files** (`MAX_FILES_TO_PROCESS=250` in production — a configurable env var; the local default is 50). Within each run it:

1. Lists all CVP blob folders (looking back 2 days by default via `CVP_PROCESS_BACK_TO_DAY`).
2. Calls `GET /folders/{name}` on em-hrs-api for each folder to get already-ingested filenames.
3. Filters out already-ingested files, then attempts up to 250 items (the cap counts *attempted* files, including ones that fail filename parsing or are skipped — not just successful POSTs to `/segments`).

Because it is capped at 250 files per 30-minute run, the maximum ingestion rate in production is **~500 files/hour** (steady state). This is entirely internal and does not affect download capacity for integrating services — but it does mean very large backlogs can take several runs to clear. The limit can be raised via the `MAX_FILES_TO_PROCESS` environment variable if needed.

---

## 7. Non-Production Environments

| Environment | Base URL (internal) | Notes |
|---|---|---|
| **AAT** (Acceptance/Test) | `http://em-hrs-api-aat.service.core-compute-aat.internal` | em-hrs-api points at its own blob storage account (not CVP). Used primarily for functional tests in the pipeline. |
| **Demo** | `http://em-hrs-api-demo.service.core-compute-demo.internal` | Connected to the **CVP sandbox** environment with **production-like connectivity** — managed identity and private endpoints for the blob storage connection. Useful for verifying integrations under prod-like auth. |
| **Preview** | Per-PR: `http://em-hrs-api-{pr-number}.service.core-compute-preview.internal` | Temporary environments spun up per pull request. No persistent recordings. |

For integration testing, **Demo** is the right environment — it connects to the CVP sandbox using production-like authentication (managed identity + private endpoints). **AAT** is mainly for pipeline functional testing and uses HRS's own blob storage account rather than CVP.

IDAM and S2S in AAT use the AAT endpoints:
- IDAM: `https://idam-web-public.aat.platform.hmcts.net/o`
- S2S: `http://rpe-service-auth-provider-aat.service.core-compute-aat.internal`

---

## 8. Summary of What an Integrating Service Needs to Request

| Item | Who provides it | Action required |
|---|---|---|
| S2S microservice registration | HMCTS Platform Engineering | Raise onboarding request; receive service name + TOTP secret |
| S2S whitelist update on em-hrs-api | HRS team | HRS team adds your service name to `S2S_NAMES_WHITELIST` and deploys |
| IDAM system user with `caseworker-hrs-searcher` | HMCTS IDAM / onboarding | Create service account; assign role |
| `recordingId` lookup mechanism | HRS team + CCD team | Agree on how the service retrieves the HRS UUID (most likely via CCD case data) |
| Load capacity review | HRS team | Before bulk/automated access in production |
| AAT access for testing | HMCTS network/VPN | Ensure your service is on HMCTS VPN or CFT network to reach internal DNS names |
