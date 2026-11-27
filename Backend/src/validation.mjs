import crypto from 'node:crypto';

const BASE62 = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';

export function generatePublicId(length = 12) {
  const safeLen = Math.max(8, Math.min(32, length));
  const out = [];
  while (out.length < safeLen) {
    const buf = crypto.randomBytes(safeLen * 2);
    for (const byte of buf) {
      if (byte < 248) {
        out.push(BASE62[byte % 62]);
        if (out.length === safeLen) break;
      }
    }
  }
  return out.join('');
}

export function hashBearerToken(rawToken) {
  return crypto.createHash('sha256').update(String(rawToken)).digest('hex');
}

export function sanitizePlainText(input, maxLength = 2000) {
  if (typeof input !== 'string') return '';
  return input
    .replace(/\u0000/g, '')
    .trim()
    .slice(0, maxLength);
}

/**
 * Prevents XSS, open-redirect, and SSRF via untrusted playback URLs (Section 22).
 * Only permits Google Drive preview embeds, YouTube embeds, or HTTPS / explicit local test harness MP4 URLs.
 */
export function validatePlaybackUrl(rawUrl, playbackMode) {
  let parsed;
  try {
    parsed = new URL(String(rawUrl));
  } catch {
    return { valid: false, reason: 'Malformed playback URL.' };
  }

  if (parsed.protocol !== 'https:' && !(parsed.protocol === 'http:' && (parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost'))) {
    return { valid: false, reason: 'Playback URL must use HTTPS.' };
  }

  // Block private link-local / cloud metadata SSRF addresses
  if (parsed.hostname === '169.254.169.254' || parsed.hostname.startsWith('10.') || parsed.hostname.startsWith('192.168.')) {
    return { valid: false, reason: 'Disallowed internal network host.' };
  }

  if (playbackMode === 'google_drive_embed') {
    const okHost = parsed.hostname === 'drive.google.com' || parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost';
    if (!okHost || !parsed.pathname.includes('/preview')) {
      return { valid: false, reason: 'Google Drive embed URL must point to drive.google.com/file/d/.../preview.' };
    }
  } else if (playbackMode === 'youtube_embed') {
    const okHost = parsed.hostname === 'www.youtube.com' || parsed.hostname === 'www.youtube-nocookie.com';
    if (!okHost || !parsed.pathname.startsWith('/embed/')) {
      return { valid: false, reason: 'YouTube embed URL must point to youtube.com/embed/...' };
    }
  }

  // Never allow OAuth tokens or API keys to be persisted inside public playback URLs
  const forbiddenParams = ['access_token', 'refresh_token', 'client_secret'];
  for (const key of forbiddenParams) {
    if (parsed.searchParams.has(key)) {
      return { valid: false, reason: `Playback URL must never contain '${key}'.` };
    }
  }

  return { valid: true, normalizedUrl: parsed.toString() };
}

export function validateSpatialCoordinates(input) {
  if (input === undefined || input === null) return { valid: true, value: null };
  if (typeof input !== 'object') return { valid: false, reason: 'spatialCoordinates must be an object.' };
  const x = Number(input.x);
  const y = Number(input.y);
  if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || x > 1 || y < 0 || y > 1) {
    return { valid: false, reason: 'spatialCoordinates x and y must be normalized within [0, 1].' };
  }
  const result = { x, y };
  if (input.width !== undefined && input.width !== null) {
    const w = Number(input.width);
    if (!Number.isFinite(w) || w < 0 || x + w > 1.000001) {
      return { valid: false, reason: 'spatialCoordinates width out of [0, 1] bounds.' };
    }
    result.width = Math.min(w, 1 - x);
  }
  if (input.height !== undefined && input.height !== null) {
    const h = Number(input.height);
    if (!Number.isFinite(h) || h < 0 || y + h > 1.000001) {
      return { valid: false, reason: 'spatialCoordinates height out of [0, 1] bounds.' };
    }
    result.height = Math.min(h, 1 - y);
  }
  return { valid: true, value: result };
}

export function capabilitiesForPlaybackMode(mode) {
  switch (mode) {
    case 'direct_media_html5':
      return {
        canPlayPauseProgrammatically: true,
        canSeekProgrammatically: true,
        canReadCurrentTime: true,
        canReadDuration: true,
        emitsPlaybackEvents: true,
        canChangePlaybackSpeed: true,
        supportsFullscreen: true,
        supportsSpatialAnnotations: true,
        supportsAutoSyncedTimestamps: true,
        supportsManualTimestamps: true,
        supportsCustomControls: true,
      };
    case 'youtube_embed':
      return {
        canPlayPauseProgrammatically: true,
        canSeekProgrammatically: true,
        canReadCurrentTime: true,
        canReadDuration: true,
        emitsPlaybackEvents: true,
        canChangePlaybackSpeed: true,
        supportsFullscreen: true,
        supportsSpatialAnnotations: false,
        supportsAutoSyncedTimestamps: true,
        supportsManualTimestamps: true,
        supportsCustomControls: false,
      };
    case 'google_drive_embed':
    default:
      return {
        canPlayPauseProgrammatically: false,
        canSeekProgrammatically: false,
        canReadCurrentTime: false,
        canReadDuration: false,
        emitsPlaybackEvents: false,
        canChangePlaybackSpeed: false,
        supportsFullscreen: true,
        supportsSpatialAnnotations: false,
        supportsAutoSyncedTimestamps: false,
        supportsManualTimestamps: true,
        supportsCustomControls: false,
      };
  }
}

export class TokenBucketRateLimiter {
  constructor({ capacity = 120, refillPerSecond = 4 } = {}) {
    this.capacity = capacity;
    this.refillPerSecond = refillPerSecond;
    this.buckets = new Map();
  }

  consume(clientKey, cost = 1) {
    const now = Date.now() / 1000;
    const entry = this.buckets.get(clientKey) || { tokens: this.capacity, lastRefill: now };
    const elapsed = Math.max(0, now - entry.lastRefill);
    entry.tokens = Math.min(this.capacity, entry.tokens + elapsed * this.refillPerSecond);
    entry.lastRefill = now;
    if (entry.tokens < cost) {
      this.buckets.set(clientKey, entry);
      return false;
    }
    entry.tokens -= cost;
    this.buckets.set(clientKey, entry);
    return true;
  }
}
