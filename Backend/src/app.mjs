import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  capabilitiesForPlaybackMode,
  generatePublicId,
  hashBearerToken,
  sanitizePlainText,
  TokenBucketRateLimiter,
  validatePlaybackUrl,
  validateSpatialCoordinates,
} from './validation.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.resolve(__dirname, '../public');
const MAX_JSON_BODY_BYTES = 64 * 1024; // 64 KiB strict metadata-only cap

const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'X-Frame-Options': 'SAMEORIGIN',
  'Content-Security-Policy': [
    "default-src 'self'",
    "script-src 'self' https://www.youtube.com",
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: https:",
    "media-src 'self' https: http://127.0.0.1:* http://localhost:* blob:",
    "frame-src 'self' https://drive.google.com https://accounts.google.com https://www.youtube.com https://www.youtube-nocookie.com",
    "connect-src 'self' https:",
    "object-src 'none'",
    "base-uri 'self'",
  ].join('; '),
};

export function createVeloApp(db, options = {}) {
  const limiter = new TokenBucketRateLimiter(options.rateLimit || { capacity: 150, refillPerSecond: 10 });
  const metrics = {
    metadataRequestsHandled: 0,
    mediaUploadAttemptsBlocked: 0,
    videoBytesRelayed: 0,
  };

  function getOrCreateAuthenticatedUser(headers) {
    const authHeader = headers['authorization'] || '';
    if (!authHeader.startsWith('Bearer ')) return null;
    const rawToken = authHeader.slice(7).trim();
    if (rawToken.length < 12) return null;

    const tokenHash = hashBearerToken(rawToken);
    const existing = db.prepare('SELECT * FROM users WHERE token_hash = ? LIMIT 1').get(tokenHash);
    if (existing) {
      return existing.account_status === 'active' ? existing : null;
    }

    const now = new Date().toISOString();
    const newUser = {
      id: crypto.randomUUID(),
      auth_subject: `velo:${tokenHash.slice(0, 16)}`,
      token_hash: tokenHash,
      display_name: sanitizePlainText(headers['x-velo-display-name'] || 'Recording Owner', 80) || 'Recording Owner',
      account_status: 'active',
      created_at: now,
    };
    db.prepare(`
      INSERT INTO users (id, auth_subject, token_hash, display_name, account_status, created_at)
      VALUES (?, ?, ?, ?, ?, ?)
    `).run(newUser.id, newUser.auth_subject, newUser.token_hash, newUser.display_name, newUser.account_status, newUser.created_at);
    return newUser;
  }

  function resolveShareContext(publicId, viewerUser) {
    const share = db.prepare(`
      SELECT
        s.id AS share_id,
        s.public_id,
        s.visibility,
        s.status AS share_status,
        s.expires_at,
        r.*
      FROM share_links s
      JOIN recordings r ON r.id = s.recording_id
      WHERE s.public_id = ?
      LIMIT 1
    `).get(publicId);

    if (!share) {
      return { allowed: false, httpStatus: 404, viewerState: 'invalid_link', error: 'Share link not found.' };
    }
    if (share.availability_status === 'deleted') {
      return { allowed: false, httpStatus: 410, viewerState: 'recording_deleted', error: 'This recording has been deleted by its owner.' };
    }
    if (share.share_status === 'revoked') {
      return { allowed: false, httpStatus: 403, viewerState: 'sharing_revoked', error: 'Sharing has been disabled for this recording.' };
    }
    if (share.expires_at && new Date(share.expires_at).getTime() < Date.now()) {
      return { allowed: false, httpStatus: 403, viewerState: 'sharing_revoked', error: 'This sharing link has expired.' };
    }

    const isOwner = Boolean(viewerUser && viewerUser.id === share.owner_id);
    if (share.visibility === 'private' && !isOwner) {
      return { allowed: false, httpStatus: 403, viewerState: 'private_recording', error: 'This recording is private.' };
    }
    if (share.visibility === 'restricted' && !isOwner) {
      if (!viewerUser) {
        return { allowed: false, httpStatus: 401, viewerState: 'access_required', error: 'Sign-in required to view this restricted recording.' };
      }
      const collab = db.prepare(`
        SELECT id FROM collaborators
        WHERE recording_id = ? AND user_id = ? AND access_status = 'active'
        LIMIT 1
      `).get(share.id, viewerUser.id);
      if (!collab) {
        return { allowed: false, httpStatus: 403, viewerState: 'access_required', error: 'You do not have collaborator access to this recording.' };
      }
    }

    return { allowed: true, isOwner, share };
  }

  async function handleRequest({ method, url, headers = {}, rawBody = Buffer.alloc(0), clientIp = '127.0.0.1' }) {
    const normalizedHeaders = {};
    for (const [k, v] of Object.entries(headers)) {
      normalizedHeaders[k.toLowerCase()] = Array.isArray(v) ? v[0] : String(v ?? '');
    }

    // 1. Strict Zero-Video-Bandwidth Guard: reject any media upload or proxy attempt immediately
    const contentType = (normalizedHeaders['content-type'] || '').toLowerCase();
    if (
      contentType.startsWith('video/') ||
      contentType.startsWith('audio/') ||
      contentType.startsWith('application/octet-stream') ||
      contentType.startsWith('multipart/form-data')
    ) {
      metrics.mediaUploadAttemptsBlocked += 1;
      return jsonResponse(415, {
        error: 'MEDIA_PAYLOAD_FORBIDDEN',
        message: 'Velo infrastructure never accepts, stores, or relays video or audio bytes. Upload directly to your connected storage provider.',
      });
    }

    if (rawBody.length > MAX_JSON_BODY_BYTES) {
      return jsonResponse(413, {
        error: 'PAYLOAD_TOO_LARGE',
        message: `Metadata payload exceeds ${MAX_JSON_BODY_BYTES} bytes.`,
      });
    }

    if (!limiter.consume(clientIp, method === 'GET' ? 1 : 2)) {
      return jsonResponse(429, {
        error: 'RATE_LIMITED',
        message: 'Too many requests. Please retry shortly.',
      });
    }

    const parsedUrl = new URL(url, 'http://localhost');
    const pathname = parsedUrl.pathname;

    // Static Branded Viewing Page & Phase 0 Harness
    if (method === 'GET' && !pathname.startsWith('/v1/')) {
      return serveStaticOrViewerShell(pathname);
    }

    metrics.metadataRequestsHandled += 1;

    let body = {};
    if (rawBody.length > 0) {
      try {
        body = JSON.parse(rawBody.toString('utf8'));
      } catch {
        return jsonResponse(400, { error: 'INVALID_JSON', message: 'Malformed JSON body.' });
      }
    }

    const currentUser = getOrCreateAuthenticatedUser(normalizedHeaders);

    // Health & Zero-Bandwidth Telemetry Endpoint
    if (method === 'GET' && pathname === '/v1/health') {
      return jsonResponse(200, {
        status: 'ok',
        videoStorageEnabled: false,
        mediaProxyEnabled: false,
        metrics,
      });
    }

    // POST /v1/recordings (Idempotent create / version upsert)
    if (method === 'POST' && pathname === '/v1/recordings') {
      if (!currentUser) return unauthorizedResponse();

      const idemKey = sanitizePlainText(normalizedHeaders['idempotency-key'] || '', 128);
      if (idemKey) {
        const cached = db.prepare('SELECT status_code, response_json FROM idempotency_keys WHERE idem_key = ? AND owner_id = ?').get(idemKey, currentUser.id);
        if (cached) {
          return jsonResponse(cached.status_code, JSON.parse(cached.response_json));
        }
      }

      const title = sanitizePlainText(body.title, 240);
      const clientRecordingId = sanitizePlainText(body.clientRecordingId || crypto.randomUUID(), 64);
      const providerType = sanitizePlainText(body.providerType || 'google_drive', 32);
      const providerFileId = sanitizePlainText(body.providerFileId, 256);
      const playbackMode = sanitizePlainText(body.playbackMode || 'google_drive_embed', 32);

      if (!title || !providerFileId) {
        return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'title and providerFileId are required.' });
      }
      if (!['google_drive', 'onedrive', 'dropbox', 'youtube', 's3_compatible', 'local_only'].includes(providerType)) {
        return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Unsupported providerType.' });
      }
      if (!['google_drive_embed', 'direct_media_html5', 'youtube_embed'].includes(playbackMode)) {
        return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Unsupported playbackMode.' });
      }

      const urlCheck = validatePlaybackUrl(body.playbackUrl, playbackMode);
      if (!urlCheck.valid) {
        return jsonResponse(400, { error: 'INVALID_PLAYBACK_URL', message: urlCheck.reason });
      }

      const durationSeconds = Math.max(0, Number(body.durationSeconds || 0));
      const width = Math.max(2, Math.trunc(Number(body.width || 1920)));
      const height = Math.max(2, Math.trunc(Number(body.height || 1080)));
      const version = Math.max(1, Math.trunc(Number(body.version || 1)));
      const availabilityStatus = ['ready', 'processing', 'provider_unavailable', 'quota_exceeded'].includes(body.availabilityStatus)
        ? body.availabilityStatus
        : 'ready';
      const now = new Date().toISOString();

      const existing = db.prepare('SELECT * FROM recordings WHERE owner_id = ? AND client_recording_id = ? LIMIT 1').get(currentUser.id, clientRecordingId);
      let recordId;
      let finalVersion = version;

      if (existing) {
        recordId = existing.id;
        finalVersion = Math.max(existing.version, version);
        db.prepare(`
          UPDATE recordings SET
            provider_type = ?,
            provider_file_id = ?,
            provider_resource_key = ?,
            playback_mode = ?,
            playback_url = ?,
            fallback_web_view_url = ?,
            title = ?,
            duration_seconds = ?,
            width = ?,
            height = ?,
            version = ?,
            availability_status = ?,
            updated_at = ?
          WHERE id = ? AND owner_id = ?
        `).run(
          providerType,
          providerFileId,
          sanitizePlainText(body.providerResourceKey || '', 128) || null,
          playbackMode,
          urlCheck.normalizedUrl,
          sanitizePlainText(body.fallbackWebViewUrl || '', 512) || null,
          title,
          durationSeconds,
          width,
          height,
          finalVersion,
          availabilityStatus,
          now,
          recordId,
          currentUser.id
        );
      } else {
        recordId = crypto.randomUUID();
        db.prepare(`
          INSERT INTO recordings (
            id, client_recording_id, owner_id, provider_type, provider_file_id, provider_resource_key,
            playback_mode, playback_url, fallback_web_view_url, title, duration_seconds, width, height,
            version, availability_status, created_at, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(
          recordId,
          clientRecordingId,
          currentUser.id,
          providerType,
          providerFileId,
          sanitizePlainText(body.providerResourceKey || '', 128) || null,
          playbackMode,
          urlCheck.normalizedUrl,
          sanitizePlainText(body.fallbackWebViewUrl || '', 512) || null,
          title,
          durationSeconds,
          width,
          height,
          finalVersion,
          availabilityStatus,
          now,
          now
        );
      }

      const responsePayload = { id: recordId, clientRecordingId, version: finalVersion, availabilityStatus };
      if (idemKey) {
        db.prepare('INSERT OR REPLACE INTO idempotency_keys (idem_key, owner_id, status_code, response_json, created_at) VALUES (?, ?, ?, ?, ?)')
          .run(idemKey, currentUser.id, existing ? 200 : 201, JSON.stringify(responsePayload), now);
      }
      return jsonResponse(existing ? 200 : 201, responsePayload);
    }

    // GET /v1/recordings (Paginated owner list)
    if (method === 'GET' && pathname === '/v1/recordings') {
      if (!currentUser) return unauthorizedResponse();
      const limit = Math.min(50, Math.max(1, Number(parsedUrl.searchParams.get('limit') || 20)));
      const offset = Math.max(0, Number(parsedUrl.searchParams.get('offset') || 0));
      const rows = db.prepare(`
        SELECT id, client_recording_id AS clientRecordingId, title, provider_type AS providerType,
               duration_seconds AS durationSeconds, width, height, version,
               availability_status AS availabilityStatus, created_at AS createdAt, updated_at AS updatedAt
        FROM recordings
        WHERE owner_id = ? AND availability_status != 'deleted'
        ORDER BY created_at DESC
        LIMIT ? OFFSET ?
      `).all(currentUser.id, limit, offset);
      return jsonResponse(200, { recordings: rows, limit, offset });
    }

    // Routes matching /v1/recordings/:id
    const recMatch = /^\/v1\/recordings\/([a-zA-Z0-9-]+)$/.exec(pathname);
    if (recMatch) {
      if (!currentUser) return unauthorizedResponse();
      const recId = recMatch[1];
      const rec = db.prepare('SELECT * FROM recordings WHERE id = ? LIMIT 1').get(recId);
      if (!rec) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Recording not found.' });
      if (rec.owner_id !== currentUser.id) {
        return jsonResponse(403, { error: 'FORBIDDEN', message: 'You do not own this recording.' });
      }

      if (method === 'GET') {
        return jsonResponse(200, formatOwnerRecording(rec));
      }

      if (method === 'PATCH') {
        const nextTitle = body.title !== undefined ? sanitizePlainText(body.title, 240) : rec.title;
        const nextVersion = body.incrementVersion ? rec.version + 1 : (body.version ? Math.max(rec.version, Math.trunc(Number(body.version))) : rec.version);
        const nextAvailability = ['ready', 'processing', 'provider_unavailable', 'quota_exceeded'].includes(body.availabilityStatus)
          ? body.availabilityStatus
          : rec.availability_status;

        let nextPlaybackUrl = rec.playback_url;
        if (body.playbackUrl) {
          const check = validatePlaybackUrl(body.playbackUrl, rec.playback_mode);
          if (!check.valid) return jsonResponse(400, { error: 'INVALID_PLAYBACK_URL', message: check.reason });
          nextPlaybackUrl = check.normalizedUrl;
        }

        const now = new Date().toISOString();
        db.prepare(`
          UPDATE recordings SET title = ?, version = ?, availability_status = ?, playback_url = ?, updated_at = ?
          WHERE id = ? AND owner_id = ?
        `).run(nextTitle || rec.title, nextVersion, nextAvailability, nextPlaybackUrl, now, rec.id, currentUser.id);
        const updated = db.prepare('SELECT * FROM recordings WHERE id = ?').get(rec.id);
        return jsonResponse(200, formatOwnerRecording(updated));
      }

      if (method === 'DELETE') {
        const now = new Date().toISOString();
        db.prepare(`UPDATE recordings SET availability_status = 'deleted', updated_at = ? WHERE id = ? AND owner_id = ?`)
          .run(now, rec.id, currentUser.id);
        db.prepare(`UPDATE share_links SET status = 'revoked', updated_at = ? WHERE recording_id = ?`)
          .run(now, rec.id);
        return jsonResponse(200, { deleted: true, id: rec.id });
      }
    }

    // POST /v1/recordings/:id/share (Create, update visibility, or rotate stable share link)
    const shareCreateMatch = /^\/v1\/recordings\/([a-zA-Z0-9-]+)\/share$/.exec(pathname);
    if (method === 'POST' && shareCreateMatch) {
      if (!currentUser) return unauthorizedResponse();
      const recId = shareCreateMatch[1];
      const rec = db.prepare('SELECT * FROM recordings WHERE id = ? LIMIT 1').get(recId);
      if (!rec) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Recording not found.' });
      if (rec.owner_id !== currentUser.id) return jsonResponse(403, { error: 'FORBIDDEN', message: 'Not recording owner.' });

      const visibility = ['private', 'anyone_with_link', 'restricted'].includes(body.visibility)
        ? body.visibility
        : 'private';
      const rotate = Boolean(body.rotatePublicId);
      const now = new Date().toISOString();

      const existingLink = db.prepare('SELECT * FROM share_links WHERE recording_id = ? ORDER BY created_at DESC LIMIT 1').get(rec.id);
      if (existingLink && !rotate) {
        db.prepare(`UPDATE share_links SET visibility = ?, status = 'active', updated_at = ? WHERE id = ?`)
          .run(visibility, now, existingLink.id);
        return jsonResponse(200, {
          publicId: existingLink.public_id,
          visibility,
          status: 'active',
          version: rec.version,
        });
      }

      if (existingLink && rotate) {
        db.prepare(`UPDATE share_links SET status = 'revoked', updated_at = ? WHERE id = ?`).run(now, existingLink.id);
      }

      const publicId = generatePublicId(12);
      db.prepare(`
        INSERT INTO share_links (id, recording_id, public_id, visibility, status, expires_at, created_at, updated_at)
        VALUES (?, ?, ?, ?, 'active', ?, ?, ?)
      `).run(crypto.randomUUID(), rec.id, publicId, visibility, body.expiresAt || null, now, now);

      return jsonResponse(201, {
        publicId,
        visibility,
        status: 'active',
        version: rec.version,
      });
    }

    // GET or DELETE /v1/shares/:publicId
    const shareMatch = /^\/v1\/shares\/([A-Za-z0-9_-]+)$/.exec(pathname);
    if (shareMatch) {
      const publicId = shareMatch[1];
      if (method === 'DELETE') {
        if (!currentUser) return unauthorizedResponse();
        const link = db.prepare(`
          SELECT s.id, r.owner_id FROM share_links s
          JOIN recordings r ON r.id = s.recording_id
          WHERE s.public_id = ? LIMIT 1
        `).get(publicId);
        if (!link) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Share link not found.' });
        if (link.owner_id !== currentUser.id) return jsonResponse(403, { error: 'FORBIDDEN', message: 'Not recording owner.' });
        db.prepare(`UPDATE share_links SET status = 'revoked', updated_at = ? WHERE id = ?`)
          .run(new Date().toISOString(), link.id);
        return jsonResponse(200, { disabled: true, publicId });
      }

      if (method === 'GET') {
        const ctx = resolveShareContext(publicId, currentUser);
        if (!ctx.allowed) {
          return jsonResponse(ctx.httpStatus, {
            viewerState: ctx.viewerState,
            error: ctx.error,
          });
        }
        const s = ctx.share;
        const capabilities = capabilitiesForPlaybackMode(s.playback_mode);
        let viewerState = 'ready';
        if (s.availability_status === 'processing') viewerState = 'processing';
        else if (s.availability_status === 'provider_unavailable') viewerState = 'provider_unavailable';
        else if (s.availability_status === 'quota_exceeded') viewerState = 'quota_exceeded';

        // Never leak internal owner_id, auth_subject, or private credentials in public share metadata
        return jsonResponse(200, {
          viewerState,
          publicId: s.public_id,
          recordingId: s.id,
          title: s.title,
          durationSeconds: s.duration_seconds,
          dimensions: { width: s.width, height: s.height },
          visibility: s.visibility,
          version: s.version,
          createdAt: s.created_at,
          isOwner: ctx.isOwner,
          storageProvider: s.provider_type,
          playbackDescriptor: {
            mode: s.playback_mode,
            playbackUrl: s.playback_url,
            fallbackWebViewUrl: s.fallback_web_view_url,
            isProcessingOnProvider: s.availability_status === 'processing',
            capabilities,
          },
        });
      }
    }

    // GET & POST /v1/shares/:publicId/comments
    const commentsMatch = /^\/v1\/shares\/([A-Za-z0-9_-]+)\/comments$/.exec(pathname);
    if (commentsMatch) {
      const publicId = commentsMatch[1];
      const ctx = resolveShareContext(publicId, currentUser);
      if (!ctx.allowed) return jsonResponse(ctx.httpStatus, { viewerState: ctx.viewerState, error: ctx.error });

      if (method === 'GET') {
        const limit = Math.min(100, Math.max(1, Number(parsedUrl.searchParams.get('limit') || 100)));
        const offset = Math.max(0, Number(parsedUrl.searchParams.get('offset') || 0));
        const rows = db.prepare(`
          SELECT * FROM comments
          WHERE recording_id = ?
          ORDER BY COALESCE(timestamp_ms, 999999999) ASC, created_at ASC
          LIMIT ? OFFSET ?
        `).all(ctx.share.id, limit, offset);

        return jsonResponse(200, {
          currentRecordingVersion: ctx.share.version,
          comments: rows.map(formatCommentRow),
        });
      }

      if (method === 'POST') {
        const commentBody = sanitizePlainText(body.body, 2000);
        if (!commentBody) {
          return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Comment body cannot be empty.' });
        }

        const capabilities = capabilitiesForPlaybackMode(ctx.share.playback_mode);
        const spatialCheck = validateSpatialCoordinates(body.spatialCoordinates);
        if (!spatialCheck.valid) {
          return jsonResponse(400, { error: 'VALIDATION_ERROR', message: spatialCheck.reason });
        }
        if (spatialCheck.value && !capabilities.supportsSpatialAnnotations) {
          return jsonResponse(400, {
            error: 'UNSUPPORTED_PLAYER_CAPABILITY',
            message: 'Spatial video annotations are disabled for providers without verified video frame coordinate control.',
          });
        }

        let timestampMs = null;
        if (body.timestampMs !== undefined && body.timestampMs !== null) {
          const parsedTs = Math.trunc(Number(body.timestampMs));
          if (!Number.isFinite(parsedTs) || parsedTs < 0) {
            return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'timestampMs must be >= 0.' });
          }
          timestampMs = parsedTs;
        }
        const isManualTimestamp = !capabilities.supportsAutoSyncedTimestamps || Boolean(body.isManualTimestamp);

        const authorName = currentUser
          ? currentUser.display_name
          : (sanitizePlainText(body.authorName, 60) || 'Guest Viewer');
        const commenterToken = sanitizePlainText(normalizedHeaders['x-viewer-session'] || '', 128);
        const authorTokenHash = currentUser ? currentUser.token_hash : (commenterToken ? hashBearerToken(commenterToken) : null);
        const now = new Date().toISOString();
        const id = crypto.randomUUID();

        db.prepare(`
          INSERT INTO comments (
            id, recording_id, recording_version, author_id, author_token_hash, author_name, is_anonymous,
            parent_comment_id, body, timestamp_ms, is_manual_timestamp, spatial_json, status, created_at, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', ?, ?)
        `).run(
          id,
          ctx.share.id,
          ctx.share.version,
          currentUser ? currentUser.id : null,
          authorTokenHash,
          authorName,
          currentUser ? 0 : 1,
          body.parentCommentId || null,
          commentBody,
          timestampMs,
          isManualTimestamp ? 1 : 0,
          spatialCheck.value ? JSON.stringify(spatialCheck.value) : null,
          now,
          now
        );

        const inserted = db.prepare('SELECT * FROM comments WHERE id = ?').get(id);
        return jsonResponse(201, formatCommentRow(inserted));
      }
    }

    // PATCH & DELETE /v1/comments/:id
    const singleCommentMatch = /^\/v1\/comments\/([a-zA-Z0-9-]+)$/.exec(pathname);
    if (singleCommentMatch) {
      const commentId = singleCommentMatch[1];
      const existing = db.prepare(`
        SELECT c.*, r.owner_id AS recording_owner_id
        FROM comments c
        JOIN recordings r ON r.id = c.recording_id
        WHERE c.id = ? LIMIT 1
      `).get(commentId);
      if (!existing) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Comment not found.' });

      const viewerSession = sanitizePlainText(normalizedHeaders['x-viewer-session'] || '', 128);
      const viewerHash = currentUser ? currentUser.token_hash : (viewerSession ? hashBearerToken(viewerSession) : null);
      const isRecordingOwner = Boolean(currentUser && currentUser.id === existing.recording_owner_id);
      const isCommentAuthor = Boolean(
        (currentUser && existing.author_id === currentUser.id) ||
        (viewerHash && existing.author_token_hash && viewerHash === existing.author_token_hash)
      );

      if (!isRecordingOwner && !isCommentAuthor) {
        return jsonResponse(403, { error: 'FORBIDDEN', message: 'Not authorized to modify this comment.' });
      }

      if (method === 'PATCH') {
        const nextBody = body.body !== undefined ? sanitizePlainText(body.body, 2000) : existing.body;
        const nextStatus = ['open', 'resolved'].includes(body.status) ? body.status : existing.status;
        if (!nextBody) return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Comment body cannot be empty.' });
        const now = new Date().toISOString();
        db.prepare('UPDATE comments SET body = ?, status = ?, updated_at = ? WHERE id = ?')
          .run(nextBody, nextStatus, now, commentId);
        return jsonResponse(200, formatCommentRow(db.prepare('SELECT * FROM comments WHERE id = ?').get(commentId)));
      }

      if (method === 'DELETE') {
        db.prepare('DELETE FROM comments WHERE id = ?').run(commentId);
        return jsonResponse(200, { deleted: true, id: commentId });
      }
    }

    // GET & POST /v1/shares/:publicId/questions (Interactive Questions, Polls & Decisions — Sections 15.4 & 15.5)
    const questionsMatch = /^\/v1\/shares\/([A-Za-z0-9_-]+)\/questions$/.exec(pathname);
    if (questionsMatch) {
      const publicId = questionsMatch[1];
      const ctx = resolveShareContext(publicId, currentUser);
      if (!ctx.allowed) return jsonResponse(ctx.httpStatus, { viewerState: ctx.viewerState, error: ctx.error });

      if (method === 'GET') {
        const questions = db.prepare('SELECT * FROM questions WHERE recording_id = ? ORDER BY created_at ASC').all(ctx.share.id);
        return jsonResponse(200, {
          questions: questions.map((q) => formatQuestionWithResults(db, q)),
        });
      }

      if (method === 'POST') {
        if (!ctx.isOwner) {
          return jsonResponse(403, { error: 'FORBIDDEN', message: 'Only the recording owner can add interactive questions or polls.' });
        }
        const title = sanitizePlainText(body.title, 240);
        const qType = sanitizePlainText(body.questionType || 'single_choice', 32);
        if (!title || !['open_ended', 'single_choice', 'multiple_choice', 'yes_no', 'approval_request', 'decision_request'].includes(qType)) {
          return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Valid questionType and title are required.' });
        }

        const qId = crypto.randomUUID();
        const now = new Date().toISOString();
        const timestampMs = body.timestampMs !== undefined && body.timestampMs !== null ? Math.max(0, Math.trunc(Number(body.timestampMs))) : null;

        db.prepare(`
          INSERT INTO questions (id, recording_id, timestamp_ms, question_type, title, description, is_required, status, created_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, 'open', ?)
        `).run(qId, ctx.share.id, timestampMs, qType, title, sanitizePlainText(body.description || '', 1000), body.isRequired ? 1 : 0, now);

        let rawOptions = Array.isArray(body.options) ? body.options.map((o) => sanitizePlainText(o, 120)).filter(Boolean) : [];
        if (rawOptions.length === 0) {
          if (qType === 'yes_no') rawOptions = ['Yes', 'No'];
          else if (qType === 'approval_request') rawOptions = ['Approved', 'Needs Changes'];
        }
        rawOptions.forEach((label, idx) => {
          db.prepare('INSERT INTO question_options (id, question_id, label, position) VALUES (?, ?, ?, ?)')
            .run(crypto.randomUUID(), qId, label, idx);
        });

        const created = db.prepare('SELECT * FROM questions WHERE id = ?').get(qId);
        return jsonResponse(201, formatQuestionWithResults(db, created));
      }
    }

    // POST /v1/questions/:id/responses
    const qRespMatch = /^\/v1\/questions\/([a-zA-Z0-9-]+)\/responses$/.exec(pathname);
    if (method === 'POST' && qRespMatch) {
      const questionId = qRespMatch[1];
      const question = db.prepare('SELECT * FROM questions WHERE id = ? LIMIT 1').get(questionId);
      if (!question) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Question not found.' });

      const respondentId = currentUser
        ? currentUser.id
        : (sanitizePlainText(normalizedHeaders['x-viewer-session'] || '', 64) || `anon-${crypto.randomUUID()}`);
      const optionIds = Array.isArray(body.optionIds)
        ? body.optionIds
        : (body.optionId ? [body.optionId] : []);
      const responseText = sanitizePlainText(body.responseText || '', 1000);
      const now = new Date().toISOString();

      // Replace previous answer by same respondent for clean idempotent voting
      db.prepare('DELETE FROM responses WHERE question_id = ? AND respondent_id = ?').run(questionId, respondentId);

      if (optionIds.length > 0) {
        for (const optId of optionIds) {
          const validOpt = db.prepare('SELECT id FROM question_options WHERE id = ? AND question_id = ?').get(String(optId), questionId);
          if (validOpt) {
            db.prepare('INSERT INTO responses (id, question_id, respondent_id, option_id, response_text, created_at) VALUES (?, ?, ?, ?, ?, ?)')
              .run(crypto.randomUUID(), questionId, respondentId, validOpt.id, responseText, now);
          }
        }
      } else if (responseText) {
        db.prepare('INSERT INTO responses (id, question_id, respondent_id, option_id, response_text, created_at) VALUES (?, ?, ?, NULL, ?, ?)')
          .run(crypto.randomUUID(), questionId, respondentId, responseText, now);
      } else {
        return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Provide optionId(s) or responseText.' });
      }

      return jsonResponse(201, formatQuestionWithResults(db, question));
    }

    // GET & POST /v1/shares/:publicId/tasks (Actionable Video Tasks — Section 15.6)
    const tasksMatch = /^\/v1\/shares\/([A-Za-z0-9_-]+)\/tasks$/.exec(pathname);
    if (tasksMatch) {
      const publicId = tasksMatch[1];
      const ctx = resolveShareContext(publicId, currentUser);
      if (!ctx.allowed) return jsonResponse(ctx.httpStatus, { viewerState: ctx.viewerState, error: ctx.error });

      if (method === 'GET') {
        const statusFilter = parsedUrl.searchParams.get('status');
        const rows = statusFilter && ['open', 'completed'].includes(statusFilter)
          ? db.prepare('SELECT * FROM tasks WHERE recording_id = ? AND status = ? ORDER BY created_at DESC').all(ctx.share.id, statusFilter)
          : db.prepare('SELECT * FROM tasks WHERE recording_id = ? ORDER BY created_at DESC').all(ctx.share.id);
        return jsonResponse(200, { tasks: rows.map(formatTaskRow) });
      }

      if (method === 'POST') {
        const title = sanitizePlainText(body.title, 240);
        if (!title) return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Task title is required.' });
        const priority = ['low', 'medium', 'high', 'urgent'].includes(body.priority) ? body.priority : 'medium';
        const spatialCheck = validateSpatialCoordinates(body.spatialCoordinates);
        if (!spatialCheck.valid) return jsonResponse(400, { error: 'VALIDATION_ERROR', message: spatialCheck.reason });

        const now = new Date().toISOString();
        const id = crypto.randomUUID();
        db.prepare(`
          INSERT INTO tasks (
            id, recording_id, related_comment_id, title, description, status, priority,
            assignee, due_date, timestamp_ms, spatial_json, external_tracker, created_at, updated_at
          ) VALUES (?, ?, ?, ?, ?, 'open', ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(
          id,
          ctx.share.id,
          body.relatedCommentId || null,
          title,
          sanitizePlainText(body.description || '', 1000),
          priority,
          sanitizePlainText(body.assignee || '', 80) || null,
          sanitizePlainText(body.dueDate || '', 32) || null,
          body.timestampMs !== undefined && body.timestampMs !== null ? Math.max(0, Math.trunc(Number(body.timestampMs))) : null,
          spatialCheck.value ? JSON.stringify(spatialCheck.value) : null,
          ['none', 'linear', 'github_issues', 'notion', 'jira', 'slack'].includes(body.externalTracker) ? body.externalTracker : 'none',
          now,
          now
        );
        return jsonResponse(201, formatTaskRow(db.prepare('SELECT * FROM tasks WHERE id = ?').get(id)));
      }
    }

    // PATCH /v1/tasks/:id (Mark completed / reopen)
    const singleTaskMatch = /^\/v1\/tasks\/([a-zA-Z0-9-]+)$/.exec(pathname);
    if (method === 'PATCH' && singleTaskMatch) {
      const taskId = singleTaskMatch[1];
      const existing = db.prepare('SELECT * FROM tasks WHERE id = ? LIMIT 1').get(taskId);
      if (!existing) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Task not found.' });
      const nextStatus = ['open', 'completed'].includes(body.status) ? body.status : existing.status;
      const now = new Date().toISOString();
      db.prepare('UPDATE tasks SET status = ?, updated_at = ? WHERE id = ?').run(nextStatus, now, taskId);
      return jsonResponse(200, formatTaskRow(db.prepare('SELECT * FROM tasks WHERE id = ?').get(taskId)));
    }

    return jsonResponse(404, { error: 'NOT_FOUND', message: 'API route not found.' });
  }

  return { handleRequest, metrics };
}

function serveStaticOrViewerShell(pathname) {
  const isViewerRoute = pathname === '/' || pathname.startsWith('/v/') || pathname.startsWith('/velo/');
  let relativeFile = isViewerRoute ? 'index.html' : pathname.replace(/^\/+/, '');
  if (relativeFile.includes('..')) {
    return jsonResponse(400, { error: 'BAD_PATH' });
  }
  const resolved = path.resolve(PUBLIC_DIR, relativeFile);
  if (!resolved.startsWith(PUBLIC_DIR) || !fs.existsSync(resolved) || fs.statSync(resolved).isDirectory()) {
    return jsonResponse(404, { error: 'NOT_FOUND' });
  }
  const ext = path.extname(resolved).toLowerCase();
  const mimeMap = {
    '.html': 'text/html; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.mjs': 'text/javascript; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.svg': 'image/svg+xml',
  };
  const body = fs.readFileSync(resolved);
  return {
    statusCode: 200,
    headers: {
      ...SECURITY_HEADERS,
      'Content-Type': mimeMap[ext] || 'text/plain; charset=utf-8',
      'Content-Length': String(body.length),
    },
    body,
  };
}

function jsonResponse(statusCode, payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  return {
    statusCode,
    headers: {
      ...SECURITY_HEADERS,
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': String(body.length),
    },
    body,
  };
}

function unauthorizedResponse() {
  return jsonResponse(401, {
    error: 'UNAUTHORIZED',
    message: 'Valid Bearer authentication token required.',
  });
}

function formatOwnerRecording(r) {
  return {
    id: r.id,
    clientRecordingId: r.client_recording_id,
    providerType: r.provider_type,
    providerFileId: r.provider_file_id,
    playbackMode: r.playback_mode,
    playbackUrl: r.playback_url,
    title: r.title,
    durationSeconds: r.duration_seconds,
    width: r.width,
    height: r.height,
    version: r.version,
    availabilityStatus: r.availability_status,
    createdAt: r.created_at,
    updatedAt: r.updated_at,
  };
}

function formatCommentRow(row) {
  return {
    id: row.id,
    recordingID: row.recording_id,
    recordingVersion: row.recording_version,
    authorID: row.author_id,
    authorName: row.author_name,
    isAnonymous: Boolean(row.is_anonymous),
    parentCommentID: row.parent_comment_id,
    body: row.body,
    timestampMs: row.timestamp_ms,
    isManualTimestamp: Boolean(row.is_manual_timestamp),
    spatialAnchor: row.spatial_json ? JSON.parse(row.spatial_json) : null,
    status: row.status,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function formatQuestionWithResults(db, q) {
  const opts = db.prepare(`
    SELECT o.id, o.label, o.position, COUNT(r.id) AS vote_count
    FROM question_options o
    LEFT JOIN responses r ON r.option_id = o.id
    WHERE o.question_id = ?
    GROUP BY o.id
    ORDER BY o.position ASC
  `).all(q.id);
  const totalRow = db.prepare('SELECT COUNT(DISTINCT respondent_id) AS cnt FROM responses WHERE question_id = ?').get(q.id);
  const openAnswers = q.question_type === 'open_ended'
    ? db.prepare('SELECT response_text AS text, created_at AS createdAt FROM responses WHERE question_id = ? ORDER BY created_at DESC LIMIT 25').all(q.id)
    : [];

  return {
    id: q.id,
    recordingID: q.recording_id,
    timestampMs: q.timestamp_ms,
    kind: q.question_type,
    title: q.title,
    details: q.description,
    isRequired: Boolean(q.is_required),
    status: q.status,
    options: opts.map((o) => ({
      id: o.id,
      label: o.label,
      position: o.position,
      voteCount: Number(o.vote_count),
    })),
    openAnswers,
    totalResponses: Number(totalRow?.cnt || 0),
    createdAt: q.created_at,
  };
}

function formatTaskRow(row) {
  return {
    id: row.id,
    recordingID: row.recording_id,
    relatedCommentID: row.related_comment_id,
    title: row.title,
    details: row.description,
    status: row.status,
    priority: row.priority,
    assignee: row.assignee,
    dueDateISO8601: row.due_date,
    timestampMs: row.timestamp_ms,
    spatialAnchor: row.spatial_json ? JSON.parse(row.spatial_json) : null,
    externalTracker: row.external_tracker,
    createdAt: row.created_at,
  };
}
