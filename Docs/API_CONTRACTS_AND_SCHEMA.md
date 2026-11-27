# Backend `/v1` API Contracts & Relational Schema

## Anti-Video-Relay & Payload Limits
- Any request with `Content-Type` matching `video/*`, `audio/*`, `multipart/form-data`, or `application/octet-stream` immediately returns `415 Unsupported Media Type` (`MEDIA_PAYLOAD_FORBIDDEN`).
- Request bodies larger than `64 KiB` (`65,536` bytes) return `413 Payload Too Large` (`PAYLOAD_TOO_LARGE`).

---

## Endpoints

| Method | Path | Auth | Description |
| :--- | :--- | :--- | :--- |
| `GET` | `/v1/health` | Public | Health check & zero-video-bandwidth verification telemetry |
| `POST` | `/v1/recordings` | Owner Bearer | Idempotent create or version update (`Idempotency-Key` supported) |
| `GET` | `/v1/recordings?limit=20&offset=0` | Owner Bearer | Paginated owner recording metadata list |
| `GET` | `/v1/recordings/:id` | Owner Bearer | Inspect owner recording metadata |
| `PATCH` | `/v1/recordings/:id` | Owner Bearer | Update title, availability status, playback URL, or version |
| `DELETE` | `/v1/recordings/:id` | Owner Bearer | Mark recording deleted & revoke associated share links |
| `POST` | `/v1/recordings/:id/share` | Owner Bearer | Create, update visibility (`private`, `anyone_with_link`, `restricted`), or rotate `publicId` |
| `GET` | `/v1/shares/:publicId` | Public / Viewer | Resolve branded viewer metadata, `viewerState`, and `playbackDescriptor` |
| `DELETE` | `/v1/shares/:publicId` | Owner Bearer | Disable / revoke branded sharing link |
| `GET` | `/v1/shares/:publicId/comments` | Viewer | List comments, replies, timestamps, and version-tagged spatial pins |
| `POST` | `/v1/shares/:publicId/comments` | Viewer | Create comment (rejects `spatialCoordinates` if player lacks support) |
| `PATCH` | `/v1/comments/:id` | Author / Owner | Edit comment text or toggle `open` / `resolved` |
| `DELETE` | `/v1/comments/:id` | Author / Owner | Delete comment |
| `GET` | `/v1/shares/:publicId/questions` | Viewer | List interactive questions, polls, and vote counts |
| `POST` | `/v1/shares/:publicId/questions` | Owner Bearer | Attach interactive question, poll, or approval request |
| `POST` | `/v1/questions/:id/responses` | Viewer | Submit idempotent poll vote or question response |
| `GET` | `/v1/shares/:publicId/tasks` | Viewer | List actionable tasks (optional `?status=open\|completed`) |
| `POST` | `/v1/shares/:publicId/tasks` | Viewer / Owner | Create task manually or linked to a comment / timestamp |
| `PATCH` | `/v1/tasks/:id` | Viewer / Owner | Mark task `completed` or reopen (`open`) |

---

## Relational Database Entities (`Backend/src/db.mjs`)
- `users`: `id`, `auth_subject`, `token_hash` (SHA-256), `display_name`, `account_status`, `created_at`
- `recordings`: `id`, `client_recording_id`, `owner_id`, `provider_type`, `provider_file_id`, `provider_resource_key`, `playback_mode`, `playback_url`, `fallback_web_view_url`, `title`, `duration_seconds`, `width`, `height`, `version`, `availability_status`, `created_at`, `updated_at`
- `share_links`: `id`, `recording_id`, `public_id` (12-char Base62), `visibility`, `status`, `expires_at`, `created_at`, `updated_at`
- `collaborators`: `id`, `recording_id`, `user_id`, `collaborator_email`, `role`, `access_status`, `created_at`
- `comments`: `id`, `recording_id`, `recording_version`, `author_id`, `author_token_hash`, `author_name`, `is_anonymous`, `parent_comment_id`, `body`, `timestamp_ms`, `is_manual_timestamp`, `spatial_json`, `status`, `created_at`, `updated_at`
- `questions`, `question_options`, `responses`: Interactive Q&A, single/multi-choice polls, yes/no, and approval decisions
- `tasks`: Action items with `status`, `priority`, `assignee`, `due_date`, `timestamp_ms`, `spatial_json`, and `external_tracker` (`linear`, `github_issues`, `notion`, `jira`, `slack`)
- `idempotency_keys`: Deduplicates retried create requests safely
