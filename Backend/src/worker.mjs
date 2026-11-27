import {
  capabilitiesForPlaybackMode,
  generatePublicId,
  hashBearerToken,
  sanitizePlainText,
  TokenBucketRateLimiter,
  validatePlaybackUrl,
  validateSpatialCoordinates,
} from './validation.mjs';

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

const limiter = new TokenBucketRateLimiter({ capacity: 150, refillPerSecond: 10 });

export default {
  async fetch(request, env) {
    try {
      return await handleWorkerRequest(request, env);
    } catch (err) {
      return jsonResponse(500, {
        error: 'INTERNAL_ERROR',
        message: err?.message || 'Unexpected worker error.',
      });
    }
  },
};

async function handleWorkerRequest(request, env) {
  const method = request.method.toUpperCase();
  const parsedUrl = new URL(request.url);
  const pathname = parsedUrl.pathname;

  // 1. Strict Zero-Video-Bandwidth Guard
  const contentType = (request.headers.get('content-type') || '').toLowerCase();
  if (
    contentType.startsWith('video/') ||
    contentType.startsWith('audio/') ||
    contentType.startsWith('application/octet-stream') ||
    contentType.startsWith('multipart/form-data')
  ) {
    return jsonResponse(415, {
      error: 'MEDIA_PAYLOAD_FORBIDDEN',
      message: 'Velo infrastructure never accepts, stores, or relays video or audio bytes. Upload directly to your connected storage provider.',
    });
  }

  // 2. Serve Static Viewer Shell & Assets for non-/v1/ GET/HEAD requests
  if ((method === 'GET' || method === 'HEAD') && !pathname.startsWith('/v1/')) {
    return serveStaticAsset(request, parsedUrl, env);
  }

  // 3. Rate limit per client IP
  const clientIp = request.headers.get('cf-connecting-ip') || 'unknown';
  if (!limiter.consume(clientIp, method === 'GET' ? 1 : 2)) {
    return jsonResponse(429, {
      error: 'RATE_LIMITED',
      message: 'Too many requests. Please retry shortly.',
    });
  }

  // 4. Health endpoint
  if (method === 'GET' && pathname === '/v1/health') {
    return jsonResponse(200, {
      status: 'ok',
      runtime: 'cloudflare-workers-d1',
      videoStorageEnabled: false,
      mediaProxyEnabled: false,
    });
  }

  // 5. Read & enforce 64 KiB JSON body cap
  let body = {};
  if (method !== 'GET' && method !== 'HEAD' && method !== 'DELETE') {
    const contentLength = Number(request.headers.get('content-length') || 0);
    if (contentLength > MAX_JSON_BODY_BYTES) {
      return jsonResponse(413, {
        error: 'PAYLOAD_TOO_LARGE',
        message: `Metadata payload exceeds ${MAX_JSON_BODY_BYTES} bytes.`,
      });
    }
    const rawBytes = new Uint8Array(await request.arrayBuffer());
    if (rawBytes.byteLength > MAX_JSON_BODY_BYTES) {
      return jsonResponse(413, {
        error: 'PAYLOAD_TOO_LARGE',
        message: `Metadata payload exceeds ${MAX_JSON_BODY_BYTES} bytes.`,
      });
    }
    if (rawBytes.byteLength > 0) {
      try {
        body = JSON.parse(new TextDecoder().decode(rawBytes));
      } catch {
        return jsonResponse(400, { error: 'INVALID_JSON', message: 'Malformed JSON body.' });
      }
    }
  }

  const db = env.DB;
  const currentUser = await getOrCreateAuthenticatedUser(db, request.headers);

  // POST /v1/recordings
  if (method === 'POST' && pathname === '/v1/recordings') {
    if (!currentUser) return unauthorizedResponse();

    const idemKey = sanitizePlainText(request.headers.get('idempotency-key') || '', 128);
    if (idemKey) {
      const cached = await db
        .prepare('SELECT status_code, response_json FROM idempotency_keys WHERE idem_key = ? AND owner_id = ?')
        .bind(idemKey, currentUser.id)
        .first();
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

    const existing = await db
      .prepare('SELECT * FROM recordings WHERE owner_id = ? AND client_recording_id = ? LIMIT 1')
      .bind(currentUser.id, clientRecordingId)
      .first();

    let recordId;
    let finalVersion = version;

    if (existing) {
      recordId = existing.id;
      finalVersion = Math.max(existing.version, version);
      await db.prepare(`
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
      `).bind(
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
      ).run();
    } else {
      recordId = crypto.randomUUID();
      await db.prepare(`
        INSERT INTO recordings (
          id, client_recording_id, owner_id, provider_type, provider_file_id, provider_resource_key,
          playback_mode, playback_url, fallback_web_view_url, title, duration_seconds, width, height,
          version, availability_status, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).bind(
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
      ).run();
    }

    const responsePayload = { id: recordId, clientRecordingId, version: finalVersion, availabilityStatus };
    if (idemKey) {
      await db
        .prepare('INSERT OR REPLACE INTO idempotency_keys (idem_key, owner_id, status_code, response_json, created_at) VALUES (?, ?, ?, ?, ?)')
        .bind(idemKey, currentUser.id, existing ? 200 : 201, JSON.stringify(responsePayload), now)
        .run();
    }
    return jsonResponse(existing ? 200 : 201, responsePayload);
  }

  // GET /v1/recordings
  if (method === 'GET' && pathname === '/v1/recordings') {
    if (!currentUser) return unauthorizedResponse();
    const limit = Math.min(50, Math.max(1, Number(parsedUrl.searchParams.get('limit') || 20)));
    const offset = Math.max(0, Number(parsedUrl.searchParams.get('offset') || 0));
    const { results } = await db.prepare(`
      SELECT id, client_recording_id AS clientRecordingId, title, provider_type AS providerType,
             duration_seconds AS durationSeconds, width, height, version,
             availability_status AS availabilityStatus, created_at AS createdAt, updated_at AS updatedAt
      FROM recordings
      WHERE owner_id = ? AND availability_status != 'deleted'
      ORDER BY created_at DESC
      LIMIT ? OFFSET ?
    `).bind(currentUser.id, limit, offset).all();
    return jsonResponse(200, { recordings: results || [], limit, offset });
  }

  // /v1/recordings/:id
  const recMatch = /^\/v1\/recordings\/([a-zA-Z0-9-]+)$/.exec(pathname);
  if (recMatch) {
    if (!currentUser) return unauthorizedResponse();
    const recId = recMatch[1];
    const rec = await db.prepare('SELECT * FROM recordings WHERE id = ? LIMIT 1').bind(recId).first();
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
      await db.prepare(`
        UPDATE recordings SET title = ?, version = ?, availability_status = ?, playback_url = ?, updated_at = ?
        WHERE id = ? AND owner_id = ?
      `).bind(nextTitle || rec.title, nextVersion, nextAvailability, nextPlaybackUrl, now, rec.id, currentUser.id).run();
      const updated = await db.prepare('SELECT * FROM recordings WHERE id = ?').bind(rec.id).first();
      return jsonResponse(200, formatOwnerRecording(updated));
    }

    if (method === 'DELETE') {
      const now = new Date().toISOString();
      await db.prepare(`UPDATE recordings SET availability_status = 'deleted', updated_at = ? WHERE id = ? AND owner_id = ?`)
        .bind(now, rec.id, currentUser.id).run();
      await db.prepare(`UPDATE share_links SET status = 'revoked', updated_at = ? WHERE recording_id = ?`)
        .bind(now, rec.id).run();
      return jsonResponse(200, { deleted: true, id: rec.id });
    }
  }

  // POST /v1/recordings/:id/share
  const shareCreateMatch = /^\/v1\/recordings\/([a-zA-Z0-9-]+)\/share$/.exec(pathname);
  if (method === 'POST' && shareCreateMatch) {
    if (!currentUser) return unauthorizedResponse();
    const recId = shareCreateMatch[1];
    const rec = await db.prepare('SELECT * FROM recordings WHERE id = ? LIMIT 1').bind(recId).first();
    if (!rec) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Recording not found.' });
    if (rec.owner_id !== currentUser.id) return jsonResponse(403, { error: 'FORBIDDEN', message: 'Not recording owner.' });

    const visibility = ['private', 'anyone_with_link', 'restricted'].includes(body.visibility)
      ? body.visibility
      : 'private';
    const rotate = Boolean(body.rotatePublicId);
    const now = new Date().toISOString();

    const existingLink = await db.prepare('SELECT * FROM share_links WHERE recording_id = ? ORDER BY created_at DESC LIMIT 1').bind(rec.id).first();
    if (existingLink && !rotate) {
      await db.prepare(`UPDATE share_links SET visibility = ?, status = 'active', updated_at = ? WHERE id = ?`)
        .bind(visibility, now, existingLink.id).run();
      return jsonResponse(200, {
        publicId: existingLink.public_id,
        visibility,
        status: 'active',
        version: rec.version,
      });
    }

    if (existingLink && rotate) {
      await db.prepare(`UPDATE share_links SET status = 'revoked', updated_at = ? WHERE id = ?`).bind(now, existingLink.id).run();
    }

    const publicId = generatePublicId(12);
    await db.prepare(`
      INSERT INTO share_links (id, recording_id, public_id, visibility, status, expires_at, created_at, updated_at)
      VALUES (?, ?, ?, ?, 'active', ?, ?, ?)
    `).bind(crypto.randomUUID(), rec.id, publicId, visibility, body.expiresAt || null, now, now).run();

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
      const link = await db.prepare(`
        SELECT s.id, r.owner_id FROM share_links s
        JOIN recordings r ON r.id = s.recording_id
        WHERE s.public_id = ? LIMIT 1
      `).bind(publicId).first();
      if (!link) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Share link not found.' });
      if (link.owner_id !== currentUser.id) return jsonResponse(403, { error: 'FORBIDDEN', message: 'Not recording owner.' });
      await db.prepare(`UPDATE share_links SET status = 'revoked', updated_at = ? WHERE id = ?`)
        .bind(new Date().toISOString(), link.id).run();
      return jsonResponse(200, { disabled: true, publicId });
    }

    if (method === 'GET') {
      const ctx = await resolveShareContext(db, publicId, currentUser);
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
    const ctx = await resolveShareContext(db, publicId, currentUser);
    if (!ctx.allowed) return jsonResponse(ctx.httpStatus, { viewerState: ctx.viewerState, error: ctx.error });

    if (method === 'GET') {
      const limit = Math.min(100, Math.max(1, Number(parsedUrl.searchParams.get('limit') || 100)));
      const offset = Math.max(0, Number(parsedUrl.searchParams.get('offset') || 0));
      const { results } = await db.prepare(`
        SELECT * FROM comments
        WHERE recording_id = ?
        ORDER BY COALESCE(timestamp_ms, 999999999) ASC, created_at ASC
        LIMIT ? OFFSET ?
      `).bind(ctx.share.id, limit, offset).all();

      return jsonResponse(200, {
        currentRecordingVersion: ctx.share.version,
        comments: (results || []).map(formatCommentRow),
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
      const commenterToken = sanitizePlainText(request.headers.get('x-viewer-session') || '', 128);
      const authorTokenHash = currentUser ? currentUser.token_hash : (commenterToken ? hashBearerToken(commenterToken) : null);
      const now = new Date().toISOString();
      const id = crypto.randomUUID();

      await db.prepare(`
        INSERT INTO comments (
          id, recording_id, recording_version, author_id, author_token_hash, author_name, is_anonymous,
          parent_comment_id, body, timestamp_ms, is_manual_timestamp, spatial_json, status, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', ?, ?)
      `).bind(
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
      ).run();

      const inserted = await db.prepare('SELECT * FROM comments WHERE id = ?').bind(id).first();
      return jsonResponse(201, formatCommentRow(inserted));
    }
  }

  // PATCH & DELETE /v1/comments/:id
  const singleCommentMatch = /^\/v1\/comments\/([a-zA-Z0-9-]+)$/.exec(pathname);
  if (singleCommentMatch) {
    const commentId = singleCommentMatch[1];
    const existing = await db.prepare(`
      SELECT c.*, r.owner_id AS recording_owner_id
      FROM comments c
      JOIN recordings r ON r.id = c.recording_id
      WHERE c.id = ? LIMIT 1
    `).bind(commentId).first();
    if (!existing) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Comment not found.' });

    const viewerSession = sanitizePlainText(request.headers.get('x-viewer-session') || '', 128);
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
      await db.prepare('UPDATE comments SET body = ?, status = ?, updated_at = ? WHERE id = ?')
        .bind(nextBody, nextStatus, now, commentId).run();
      return jsonResponse(200, formatCommentRow(await db.prepare('SELECT * FROM comments WHERE id = ?').bind(commentId).first()));
    }

    if (method === 'DELETE') {
      await db.prepare('DELETE FROM comments WHERE id = ?').bind(commentId).run();
      return jsonResponse(200, { deleted: true, id: commentId });
    }
  }

  // GET & POST /v1/shares/:publicId/questions
  const questionsMatch = /^\/v1\/shares\/([A-Za-z0-9_-]+)\/questions$/.exec(pathname);
  if (questionsMatch) {
    const publicId = questionsMatch[1];
    const ctx = await resolveShareContext(db, publicId, currentUser);
    if (!ctx.allowed) return jsonResponse(ctx.httpStatus, { viewerState: ctx.viewerState, error: ctx.error });

    if (method === 'GET') {
      const { results } = await db.prepare('SELECT * FROM questions WHERE recording_id = ? ORDER BY created_at ASC').bind(ctx.share.id).all();
      const formatted = [];
      for (const q of results || []) {
        formatted.push(await formatQuestionWithResults(db, q));
      }
      return jsonResponse(200, { questions: formatted });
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

      await db.prepare(`
        INSERT INTO questions (id, recording_id, timestamp_ms, question_type, title, description, is_required, status, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, 'open', ?)
      `).bind(qId, ctx.share.id, timestampMs, qType, title, sanitizePlainText(body.description || '', 1000), body.isRequired ? 1 : 0, now).run();

      let rawOptions = Array.isArray(body.options) ? body.options.map((o) => sanitizePlainText(o, 120)).filter(Boolean) : [];
      if (rawOptions.length === 0) {
        if (qType === 'yes_no') rawOptions = ['Yes', 'No'];
        else if (qType === 'approval_request') rawOptions = ['Approved', 'Needs Changes'];
      }
      for (let idx = 0; idx < rawOptions.length; idx++) {
        await db.prepare('INSERT INTO question_options (id, question_id, label, position) VALUES (?, ?, ?, ?)')
          .bind(crypto.randomUUID(), qId, rawOptions[idx], idx).run();
      }

      const created = await db.prepare('SELECT * FROM questions WHERE id = ?').bind(qId).first();
      return jsonResponse(201, await formatQuestionWithResults(db, created));
    }
  }

  // POST /v1/questions/:id/responses
  const qRespMatch = /^\/v1\/questions\/([a-zA-Z0-9-]+)\/responses$/.exec(pathname);
  if (method === 'POST' && qRespMatch) {
    const questionId = qRespMatch[1];
    const question = await db.prepare('SELECT * FROM questions WHERE id = ? LIMIT 1').bind(questionId).first();
    if (!question) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Question not found.' });

    const respondentId = currentUser
      ? currentUser.id
      : (sanitizePlainText(request.headers.get('x-viewer-session') || '', 64) || `anon-${crypto.randomUUID()}`);
    const optionIds = Array.isArray(body.optionIds)
      ? body.optionIds
      : (body.optionId ? [body.optionId] : []);
    const responseText = sanitizePlainText(body.responseText || '', 1000);
    const now = new Date().toISOString();

    await db.prepare('DELETE FROM responses WHERE question_id = ? AND respondent_id = ?').bind(questionId, respondentId).run();

    if (optionIds.length > 0) {
      for (const optId of optionIds) {
        const validOpt = await db.prepare('SELECT id FROM question_options WHERE id = ? AND question_id = ?').bind(String(optId), questionId).first();
        if (validOpt) {
          await db.prepare('INSERT INTO responses (id, question_id, respondent_id, option_id, response_text, created_at) VALUES (?, ?, ?, ?, ?, ?)')
            .bind(crypto.randomUUID(), questionId, respondentId, validOpt.id, responseText, now).run();
        }
      }
    } else if (responseText) {
      await db.prepare('INSERT INTO responses (id, question_id, respondent_id, option_id, response_text, created_at) VALUES (?, ?, ?, NULL, ?, ?)')
        .bind(crypto.randomUUID(), questionId, respondentId, responseText, now).run();
    } else {
      return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Provide optionId(s) or responseText.' });
    }

    return jsonResponse(201, await formatQuestionWithResults(db, question));
  }

  // GET & POST /v1/shares/:publicId/tasks
  const tasksMatch = /^\/v1\/shares\/([A-Za-z0-9_-]+)\/tasks$/.exec(pathname);
  if (tasksMatch) {
    const publicId = tasksMatch[1];
    const ctx = await resolveShareContext(db, publicId, currentUser);
    if (!ctx.allowed) return jsonResponse(ctx.httpStatus, { viewerState: ctx.viewerState, error: ctx.error });

    if (method === 'GET') {
      const statusFilter = parsedUrl.searchParams.get('status');
      const { results } = statusFilter && ['open', 'completed'].includes(statusFilter)
        ? await db.prepare('SELECT * FROM tasks WHERE recording_id = ? AND status = ? ORDER BY created_at DESC').bind(ctx.share.id, statusFilter).all()
        : await db.prepare('SELECT * FROM tasks WHERE recording_id = ? ORDER BY created_at DESC').bind(ctx.share.id).all();
      return jsonResponse(200, { tasks: (results || []).map(formatTaskRow) });
    }

    if (method === 'POST') {
      const title = sanitizePlainText(body.title, 240);
      if (!title) return jsonResponse(400, { error: 'VALIDATION_ERROR', message: 'Task title is required.' });
      const priority = ['low', 'medium', 'high', 'urgent'].includes(body.priority) ? body.priority : 'medium';
      const spatialCheck = validateSpatialCoordinates(body.spatialCoordinates);
      if (!spatialCheck.valid) return jsonResponse(400, { error: 'VALIDATION_ERROR', message: spatialCheck.reason });

      const now = new Date().toISOString();
      const id = crypto.randomUUID();
      await db.prepare(`
        INSERT INTO tasks (
          id, recording_id, related_comment_id, title, description, status, priority,
          assignee, due_date, timestamp_ms, spatial_json, external_tracker, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, 'open', ?, ?, ?, ?, ?, ?, ?, ?)
      `).bind(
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
      ).run();
      const created = await db.prepare('SELECT * FROM tasks WHERE id = ?').bind(id).first();
      return jsonResponse(201, formatTaskRow(created));
    }
  }

  // PATCH /v1/tasks/:id
  const singleTaskMatch = /^\/v1\/tasks\/([a-zA-Z0-9-]+)$/.exec(pathname);
  if (method === 'PATCH' && singleTaskMatch) {
    const taskId = singleTaskMatch[1];
    const existing = await db.prepare('SELECT * FROM tasks WHERE id = ? LIMIT 1').bind(taskId).first();
    if (!existing) return jsonResponse(404, { error: 'NOT_FOUND', message: 'Task not found.' });
    const nextStatus = ['open', 'completed'].includes(body.status) ? body.status : existing.status;
    const now = new Date().toISOString();
    await db.prepare('UPDATE tasks SET status = ?, updated_at = ? WHERE id = ?').bind(nextStatus, now, taskId).run();
    return jsonResponse(200, formatTaskRow(await db.prepare('SELECT * FROM tasks WHERE id = ?').bind(taskId).first()));
  }

  return jsonResponse(404, { error: 'NOT_FOUND', message: 'API route not found.' });
}

async function getOrCreateAuthenticatedUser(db, headers) {
  const authHeader = headers.get('authorization') || '';
  if (!authHeader.startsWith('Bearer ')) return null;
  const rawToken = authHeader.slice(7).trim();
  if (rawToken.length < 12) return null;

  const tokenHash = hashBearerToken(rawToken);
  const existing = await db.prepare('SELECT * FROM users WHERE token_hash = ? LIMIT 1').bind(tokenHash).first();
  if (existing) {
    return existing.account_status === 'active' ? existing : null;
  }

  const now = new Date().toISOString();
  const newUser = {
    id: crypto.randomUUID(),
    auth_subject: `velo:${tokenHash.slice(0, 16)}`,
    token_hash: tokenHash,
    display_name: sanitizePlainText(headers.get('x-velo-display-name') || 'Recording Owner', 80) || 'Recording Owner',
    account_status: 'active',
    created_at: now,
  };
  await db.prepare(`
    INSERT INTO users (id, auth_subject, token_hash, display_name, account_status, created_at)
    VALUES (?, ?, ?, ?, ?, ?)
  `).bind(newUser.id, newUser.auth_subject, newUser.token_hash, newUser.display_name, newUser.account_status, newUser.created_at).run();
  return newUser;
}

async function resolveShareContext(db, publicId, viewerUser) {
  const share = await db.prepare(`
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
  `).bind(publicId).first();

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
    const collab = await db.prepare(`
      SELECT id FROM collaborators
      WHERE recording_id = ? AND user_id = ? AND access_status = 'active'
      LIMIT 1
    `).bind(share.id, viewerUser.id).first();
    if (!collab) {
      return { allowed: false, httpStatus: 403, viewerState: 'access_required', error: 'You do not have collaborator access to this recording.' };
    }
  }

  return { allowed: true, isOwner, share };
}

async function serveStaticAsset(request, parsedUrl, env) {
  if (!env.ASSETS) {
    return jsonResponse(500, { error: 'ASSETS_UNCONFIGURED', message: 'Static assets binding is missing.' });
  }
  const pathname = parsedUrl.pathname;
  const isViewerRoute = pathname === '/' || pathname.startsWith('/v/') || pathname.startsWith('/velo/');
  const targetUrl = new URL(request.url);
  if (isViewerRoute) {
    targetUrl.pathname = '/index.html';
  }
  const assetRes = await env.ASSETS.fetch(new Request(targetUrl.toString(), request));
  if (assetRes.status === 404) {
    return jsonResponse(404, { error: 'NOT_FOUND' });
  }
  const headers = new Headers(assetRes.headers);
  for (const [k, v] of Object.entries(SECURITY_HEADERS)) {
    headers.set(k, v);
  }
  return new Response(assetRes.body, {
    status: assetRes.status,
    statusText: assetRes.statusText,
    headers,
  });
}

function jsonResponse(statusCode, payload) {
  return new Response(JSON.stringify(payload), {
    status: statusCode,
    headers: {
      ...SECURITY_HEADERS,
      'Content-Type': 'application/json; charset=utf-8',
    },
  });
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

async function formatQuestionWithResults(db, q) {
  const { results: opts } = await db.prepare(`
    SELECT o.id, o.label, o.position, COUNT(r.id) AS vote_count
    FROM question_options o
    LEFT JOIN responses r ON r.option_id = o.id
    WHERE o.question_id = ?
    GROUP BY o.id
    ORDER BY o.position ASC
  `).bind(q.id).all();
  const totalRow = await db.prepare('SELECT COUNT(DISTINCT respondent_id) AS cnt FROM responses WHERE question_id = ?').bind(q.id).first();
  const openAnswersRes = q.question_type === 'open_ended'
    ? await db.prepare('SELECT response_text AS text, created_at AS createdAt FROM responses WHERE question_id = ? ORDER BY created_at DESC LIMIT 25').bind(q.id).all()
    : { results: [] };

  return {
    id: q.id,
    recordingID: q.recording_id,
    timestampMs: q.timestamp_ms,
    kind: q.question_type,
    title: q.title,
    details: q.description,
    isRequired: Boolean(q.is_required),
    status: q.status,
    options: (opts || []).map((o) => ({
      id: o.id,
      label: o.label,
      position: o.position,
      voteCount: Number(o.vote_count),
    })),
    openAnswers: openAnswersRes.results || [],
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
