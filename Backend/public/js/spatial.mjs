/**
 * Isomorphic Spatial Video Coordinate Math (Section 15.3).
 * Computes normalized [0, 1] coordinates strictly relative to the rendered video content rectangle
 * inside an aspect-fit container — resilient to letterboxing, pillarboxing, responsive resize, and fullscreen.
 */

export function containedVideoRect(containerWidth, containerHeight, videoWidth, videoHeight) {
  if (containerWidth <= 0 || containerHeight <= 0 || videoWidth <= 0 || videoHeight <= 0) {
    return null;
  }
  const containerAspect = containerWidth / containerHeight;
  const videoAspect = videoWidth / videoHeight;

  if (containerAspect > videoAspect) {
    // Pillarbox (left & right bars)
    const height = containerHeight;
    const width = height * videoAspect;
    const originX = (containerWidth - width) / 2;
    return { originX, originY: 0, width, height };
  }
  // Letterbox (top & bottom bars) or exact fit
  const width = containerWidth;
  const height = width / videoAspect;
  const originY = (containerHeight - height) / 2;
  return { originX: 0, originY, width, height };
}

export function normalizeContainerPoint(containerX, containerY, containerWidth, containerHeight, videoWidth, videoHeight) {
  const rect = containedVideoRect(containerWidth, containerHeight, videoWidth, videoHeight);
  if (!rect) return null;

  const eps = 1e-6;
  if (
    containerX < rect.originX - eps ||
    containerX > rect.originX + rect.width + eps ||
    containerY < rect.originY - eps ||
    containerY > rect.originY + rect.height + eps
  ) {
    return null; // Click fell inside black letterbox/pillarbox bars
  }

  const x = Math.min(1, Math.max(0, (containerX - rect.originX) / rect.width));
  const y = Math.min(1, Math.max(0, (containerY - rect.originY) / rect.height));
  return { x, y };
}

export function projectNormalizedAnchor(anchor, containerWidth, containerHeight, videoWidth, videoHeight) {
  const rect = containedVideoRect(containerWidth, containerHeight, videoWidth, videoHeight);
  if (!rect || !anchor) return null;
  return {
    left: rect.originX + anchor.x * rect.width,
    top: rect.originY + anchor.y * rect.height,
    width: (anchor.width || 0) * rect.width,
    height: (anchor.height || 0) * rect.height,
  };
}

export function formatMilliseconds(ms) {
  const clamped = Math.max(0, Math.trunc(Number(ms || 0)));
  const totalSeconds = Math.floor(clamped / 1000);
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = Math.floor((totalSeconds % 3600) / 60);
  const seconds = totalSeconds % 60;
  const pad = (n) => String(n).padStart(2, '0');
  return hours > 0 ? `${hours}:${pad(minutes)}:${pad(seconds)}` : `${pad(minutes)}:${pad(seconds)}`;
}

export function parseManualTimestampMs(str) {
  if (typeof str !== 'string') return null;
  const trimmed = str.trim();
  if (!trimmed) return null;
  const parts = trimmed.split(':').map((p) => Number(p));
  if (parts.some((n) => !Number.isInteger(n) || n < 0)) return null;
  if (parts.length === 2 && parts[1] < 60) {
    return (parts[0] * 60 + parts[1]) * 1000;
  }
  if (parts.length === 3 && parts[1] < 60 && parts[2] < 60) {
    return (parts[0] * 3600 + parts[1] * 60 + parts[2]) * 1000;
  }
  return null;
}
