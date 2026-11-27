import { createPlayerForDescriptor } from './players.mjs';
import {
  formatMilliseconds,
  normalizeContainerPoint,
  parseManualTimestampMs,
  projectNormalizedAnchor,
} from './spatial.mjs';

const VIEWER_STATE_COPY = {
  loading: ['Loading Velo recording…', 'Preparing your shared video view.'],
  processing: ['Preparing HD Stream…', 'Your recording was uploaded to cloud storage and is finishing initial stream processing. Reload in a few seconds.'],
  access_required: ['Permission Required', 'This recording has restricted access. Sign in with an authorized account to watch.'],
  private_recording: ['Private Recording', 'Only the recording owner currently has access to this video.'],
  sharing_revoked: ['Link Disabled', 'The owner has turned off or rotated this Velo link.'],
  recording_deleted: ['Recording Removed', 'This recording was deleted by its owner.'],
  invalid_link: ['Invalid Velo Link', 'Check that you opened the complete Velo sharing URL.'],
  provider_unavailable: ['Cloud Stream Temporarily Unavailable', 'Cloud storage could not be reached from your network right now.'],
  quota_exceeded: ['Stream Bandwidth Limit Reached', 'Cloud playback bandwidth for this file is temporarily throttled. Try again shortly.'],
  browser_incompatible: ['Playback Unsupported in Browser', 'Your current browser could not initialize the video decoder.'],
  network_failure: ['Connection Error', 'Could not reach the Velo sharing service. Check your connection and refresh.'],
};

const sessionKey = (() => {
  const existing = localStorage.getItem('velo_viewer_session');
  if (existing) return existing;
  const generated = `vws_${Math.random().toString(36).slice(2)}${Date.now().toString(36)}`;
  localStorage.setItem('velo_viewer_session', generated);
  return generated;
})();

let shareData = null;
let activePlayer = null;
let commentsCache = [];
let pendingSpatialAnchor = null;
let isPlacingSpatialPin = false;

const stateScreen = document.getElementById('viewerStateScreen');
const stateHeading = document.getElementById('stateHeading');
const stateDescription = document.getElementById('stateDescription');
const viewerMain = document.getElementById('viewerMain');
const playerStageWrap = document.getElementById('playerStageWrap');
const playerMount = document.getElementById('playerMount');
const spatialLayer = document.getElementById('spatialLayer');
const customControlsBar = document.getElementById('customControlsBar');
const playPauseBtn = document.getElementById('playPauseBtn');
const timeReadout = document.getElementById('timeReadout');
const seekSlider = document.getElementById('seekSlider');
const speedSelect = document.getElementById('speedSelect');
const spatialModeBtn = document.getElementById('spatialModeBtn');
const fullscreenBtn = document.getElementById('fullscreenBtn');
const copyPageLinkBtn = document.getElementById('copyPageLinkBtn');
const processingNotice = document.getElementById('processingNotice');
const reloadPlayerBtn = document.getElementById('reloadPlayerBtn');
const fallbackStreamLink = document.getElementById('fallbackStreamLink');
const headerTitleCrumb = document.getElementById('headerTitleCrumb');

function showViewerState(stateKey) {
  const [heading, desc] = VIEWER_STATE_COPY[stateKey] || VIEWER_STATE_COPY.invalid_link;
  stateHeading.textContent = heading;
  stateDescription.textContent = desc;
  stateScreen.classList.remove('hidden');
  viewerMain.classList.add('hidden');
}

function extractPublicId() {
  const parts = window.location.pathname.split('/').filter(Boolean);
  if ((parts[0] === 'v' || parts[0] === 'velo') && parts[1]) return parts[1];
  return new URLSearchParams(window.location.search).get('id');
}

function formatProviderBadge(providerType) {
  switch (providerType) {
    case 'google_drive': return 'Cloud Stream';
    case 's3_compatible': return 'Direct HD';
    case 'youtube': return 'YouTube HD';
    default: return 'Cloud Video';
  }
}

function initialsForName(name) {
  const parts = String(name || 'V').trim().split(/\s+/).filter(Boolean);
  if (parts.length >= 2) return (parts[0][0] + parts[1][0]).toUpperCase();
  return (parts[0] || 'V').slice(0, 2).toUpperCase();
}

async function apiFetch(path, options = {}) {
  const headers = {
    'X-Viewer-Session': sessionKey,
    ...(options.headers || {}),
  };
  const res = await fetch(path, { ...options, headers });
  const json = await res.json().catch(() => ({}));
  return { ok: res.ok, status: res.status, data: json };
}

async function bootstrapViewer() {
  const publicId = extractPublicId();
  if (!publicId) {
    showViewerState('invalid_link');
    return;
  }

  let res;
  try {
    res = await apiFetch(`/v1/shares/${encodeURIComponent(publicId)}`);
  } catch {
    showViewerState('network_failure');
    return;
  }

  if (!res.ok) {
    showViewerState(res.data.viewerState || 'invalid_link');
    return;
  }

  shareData = res.data;
  if (shareData.viewerState && shareData.viewerState !== 'ready' && shareData.viewerState !== 'processing') {
    showViewerState(shareData.viewerState);
    return;
  }

  stateScreen.classList.add('hidden');
  viewerMain.classList.remove('hidden');

  document.title = `${shareData.title} — Velo`;
  document.getElementById('videoTitle').textContent = shareData.title;
  if (headerTitleCrumb) headerTitleCrumb.textContent = shareData.title;

  const durStr = shareData.durationSeconds > 0
    ? formatMilliseconds(Math.round(shareData.durationSeconds * 1000))
    : 'HD';
  const heightPx = shareData.dimensions?.height || 1080;
  document.getElementById('durationSpecBadge').textContent = `${durStr} • ${heightPx}p`;
  document.getElementById('providerBadge').textContent = formatProviderBadge(shareData.storageProvider);
  document.getElementById('versionBadge').textContent = shareData.version > 1 ? `v${shareData.version}` : '';
  document.getElementById('privacyNotice').textContent =
    shareData.visibility === 'anyone_with_link'
      ? 'Shared via Velo Link'
      : `Access: ${shareData.visibility}`;

  if (shareData.playbackDescriptor?.isProcessingOnProvider) {
    processingNotice?.classList.remove('hidden');
  } else {
    processingNotice?.classList.add('hidden');
  }

  if (shareData.playbackDescriptor?.fallbackWebViewUrl && fallbackStreamLink) {
    fallbackStreamLink.href = shareData.playbackDescriptor.fallbackWebViewUrl;
    fallbackStreamLink.classList.remove('hidden');
  }

  mountCapabilityAwarePlayer(shareData.playbackDescriptor);
  await Promise.all([loadComments(), loadQuestions(), loadTasks()]);
}

function mountCapabilityAwarePlayer(descriptor) {
  if (activePlayer) activePlayer.destroy();

  activePlayer = createPlayerForDescriptor(descriptor, {
    onTimeUpdate: (curMs, durMs) => {
      timeReadout.textContent = `${formatMilliseconds(curMs)} / ${formatMilliseconds(durMs)}`;
      if (durMs > 0) {
        seekSlider.value = String(Math.round((curMs / durMs) * 1000));
      }
      renderSpatialPins(curMs);
    },
    onPlayStateChange: (playing) => {
      playPauseBtn.textContent = playing ? 'Pause' : 'Play';
    },
    onMediaError: () => {
      showViewerState('browser_incompatible');
    },
  });

  activePlayer.mount(playerMount);
  const caps = activePlayer.capabilities;

  document.getElementById('capabilityBadge').textContent = caps.supportsSpatialAnnotations
    ? 'Interactive Canvas'
    : '';

  if (caps.supportsCustomControls) {
    customControlsBar.classList.remove('hidden');
  } else {
    customControlsBar.classList.add('hidden');
  }

  document.getElementById('timestampModeHint').textContent = caps.supportsAutoSyncedTimestamps
    ? 'Timestamp attaches automatically'
    : 'Optional: add MM:SS to reference a moment';
}

function renderSpatialPins(currentMs = 0) {
  spatialLayer.replaceChildren();
  if (!activePlayer?.capabilities.supportsSpatialAnnotations || !shareData) return;

  const rect = spatialLayer.getBoundingClientRect();
  const dims = activePlayer.getIntrinsicDimensions?.() || shareData.dimensions;

  commentsCache
    .filter((c) => c.spatialAnchor && c.recordingVersion === shareData.version && c.status !== 'resolved')
    .filter((c) => c.timestampMs === null || Math.abs(c.timestampMs - currentMs) <= 2500)
    .forEach((comment, idx) => {
      const projected = projectNormalizedAnchor(
        comment.spatialAnchor,
        rect.width,
        rect.height,
        dims.width,
        dims.height
      );
      if (!projected) return;
      const pin = document.createElement('button');
      pin.className = 'spatial-pin';
      pin.style.left = `${projected.left}px`;
      pin.style.top = `${projected.top}px`;
      pin.textContent = String(idx + 1);
      pin.title = `${comment.authorName}: ${comment.body}`;
      pin.addEventListener('click', () => {
        if (comment.timestampMs !== null) activePlayer.seekToMs(comment.timestampMs);
      });
      spatialLayer.appendChild(pin);
    });
}

async function loadComments() {
  const res = await apiFetch(`/v1/shares/${encodeURIComponent(shareData.publicId)}/comments`);
  if (!res.ok) return;
  commentsCache = res.data.comments || [];
  const container = document.getElementById('commentsList');
  container.replaceChildren();

  if (commentsCache.length === 0) {
    const empty = document.createElement('div');
    empty.className = 'empty-state-note';
    empty.textContent = 'No comments yet — react above or leave the first note.';
    container.appendChild(empty);
    return;
  }

  for (const c of commentsCache) {
    const card = document.createElement('div');
    card.className = 'item-card';

    const head = document.createElement('div');
    head.className = 'item-head';

    const authorWrap = document.createElement('div');
    authorWrap.className = 'author-pill';
    const avatar = document.createElement('span');
    avatar.className = 'avatar-circle';
    avatar.textContent = initialsForName(c.authorName);
    const authorSpan = document.createElement('strong');
    authorSpan.textContent = c.authorName || 'Viewer';
    authorWrap.append(avatar, authorSpan);
    head.appendChild(authorWrap);

    const badgesWrap = document.createElement('div');
    badgesWrap.style.display = 'flex';
    badgesWrap.style.gap = '6px';

    if (c.timestampMs !== null && c.timestampMs !== undefined) {
      const tsBtn = document.createElement('button');
      tsBtn.className = 'ts-chip';
      tsBtn.textContent = formatMilliseconds(c.timestampMs);
      tsBtn.addEventListener('click', () => {
        if (activePlayer.capabilities.canSeekProgrammatically) {
          activePlayer.seekToMs(c.timestampMs);
        }
      });
      badgesWrap.appendChild(tsBtn);
    }

    if (c.spatialAnchor) {
      const sp = document.createElement('span');
      sp.className = 'badge';
      sp.textContent = c.recordingVersion === shareData.version ? 'Pin' : `v${c.recordingVersion}`;
      badgesWrap.appendChild(sp);
    }

    head.appendChild(badgesWrap);
    card.appendChild(head);

    const bodyP = document.createElement('div');
    bodyP.textContent = c.body;
    card.appendChild(bodyP);

    const actions = document.createElement('div');
    actions.style.marginTop = '8px';
    actions.style.display = 'flex';
    actions.style.gap = '8px';

    const resolveBtn = document.createElement('button');
    resolveBtn.className = 'btn mini ghost';
    resolveBtn.textContent = c.status === 'resolved' ? '✓ Resolved' : 'Mark Resolved';
    resolveBtn.addEventListener('click', async () => {
      await apiFetch(`/v1/comments/${encodeURIComponent(c.id)}`, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ status: c.status === 'resolved' ? 'open' : 'resolved' }),
      });
      await loadComments();
    });
    actions.appendChild(resolveBtn);

    card.appendChild(actions);
    container.appendChild(card);
  }

  renderSpatialPins(activePlayer?.getCurrentTimeMs?.() || 0);
}

async function loadQuestions() {
  const res = await apiFetch(`/v1/shares/${encodeURIComponent(shareData.publicId)}/questions`);
  if (!res.ok) return;
  const list = document.getElementById('questionsList');
  list.replaceChildren();

  const questions = res.data.questions || [];
  if (questions.length === 0) {
    const empty = document.createElement('div');
    empty.className = 'empty-state-note';
    empty.textContent = 'No polls or decision prompts attached to this recording yet.';
    list.appendChild(empty);
    return;
  }

  for (const q of questions) {
    const card = document.createElement('div');
    card.className = 'item-card';
    const title = document.createElement('strong');
    title.textContent = q.title;
    card.appendChild(title);

    if (q.options.length > 0) {
      for (const opt of q.options) {
        const optBtn = document.createElement('button');
        optBtn.className = 'btn mini';
        optBtn.style.width = '100%';
        optBtn.style.marginTop = '8px';
        optBtn.style.justifyContent = 'space-between';
        const l = document.createElement('span');
        l.textContent = opt.label;
        const r = document.createElement('span');
        r.textContent = `${opt.voteCount}`;
        optBtn.append(l, r);
        optBtn.addEventListener('click', async () => {
          await apiFetch(`/v1/questions/${encodeURIComponent(q.id)}/responses`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ optionId: opt.id }),
          });
          await loadQuestions();
        });
        card.appendChild(optBtn);
      }
    }
    list.appendChild(card);
  }
}

async function loadTasks() {
  const res = await apiFetch(`/v1/shares/${encodeURIComponent(shareData.publicId)}/tasks`);
  if (!res.ok) return;
  const list = document.getElementById('tasksList');
  list.replaceChildren();

  const tasks = res.data.tasks || [];
  if (tasks.length === 0) {
    const empty = document.createElement('div');
    empty.className = 'empty-state-note';
    empty.textContent = 'No action items yet.';
    list.appendChild(empty);
    return;
  }

  for (const t of tasks) {
    const card = document.createElement('div');
    card.className = 'item-card';
    card.style.display = 'flex';
    card.style.justifyContent = 'space-between';
    card.style.alignItems = 'center';
    card.style.gap = '10px';

    const label = document.createElement('span');
    label.textContent = `[${t.priority.toUpperCase()}] ${t.title}`;
    if (t.status === 'completed') {
      label.style.textDecoration = 'line-through';
      label.style.opacity = '0.6';
    }

    const toggle = document.createElement('button');
    toggle.className = 'btn mini';
    toggle.textContent = t.status === 'completed' ? 'Reopen' : 'Done';
    toggle.addEventListener('click', async () => {
      await apiFetch(`/v1/tasks/${encodeURIComponent(t.id)}`, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ status: t.status === 'completed' ? 'open' : 'completed' }),
      });
      await loadTasks();
    });

    card.append(label, toggle);
    list.appendChild(card);
  }
}

// UI Events
playPauseBtn?.addEventListener('click', () => activePlayer?.togglePlay?.());
seekSlider?.addEventListener('input', () => {
  const dur = activePlayer?.getDurationMs?.() || 0;
  if (dur > 0) activePlayer.seekToMs((Number(seekSlider.value) / 1000) * dur);
});
speedSelect?.addEventListener('change', () => activePlayer?.setPlaybackRate?.(Number(speedSelect.value)));
fullscreenBtn?.addEventListener('click', () => activePlayer?.requestFullscreen?.(playerStageWrap));

reloadPlayerBtn?.addEventListener('click', () => {
  if (shareData?.playbackDescriptor) {
    mountCapabilityAwarePlayer(shareData.playbackDescriptor);
  }
});

document.querySelectorAll('.reaction-chip').forEach((chip) => {
  chip.addEventListener('click', async () => {
    if (!shareData) return;
    const emoji = chip.dataset.reaction || '👍';
    const authorEl = document.getElementById('authorNameInput');
    const autoMs = activePlayer?.capabilities.canReadCurrentTime ? activePlayer.getCurrentTimeMs() : null;
    await apiFetch(`/v1/shares/${encodeURIComponent(shareData.publicId)}/comments`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        body: `Reacted ${emoji}`,
        authorName: authorEl?.value || '',
        timestampMs: autoMs,
        isManualTimestamp: !activePlayer?.capabilities.supportsAutoSyncedTimestamps,
      }),
    });
    await loadComments();
  });
});

spatialModeBtn?.addEventListener('click', () => {
  if (!activePlayer?.capabilities.supportsSpatialAnnotations) return;
  activePlayer.pause?.();
  isPlacingSpatialPin = !isPlacingSpatialPin;
  spatialLayer.classList.toggle('annotating', isPlacingSpatialPin);
});

spatialLayer?.addEventListener('click', (ev) => {
  if (!isPlacingSpatialPin || !activePlayer?.capabilities.supportsSpatialAnnotations) return;
  const rect = spatialLayer.getBoundingClientRect();
  const dims = activePlayer.getIntrinsicDimensions?.() || shareData.dimensions;
  const norm = normalizeContainerPoint(
    ev.clientX - rect.left,
    ev.clientY - rect.top,
    rect.width,
    rect.height,
    dims.width,
    dims.height
  );
  if (!norm) return;
  pendingSpatialAnchor = norm;
  isPlacingSpatialPin = false;
  spatialLayer.classList.remove('annotating');
  const badge = document.getElementById('pendingSpatialBadge');
  badge.textContent = `Pin attached (${(norm.x * 100).toFixed(1)}%, ${(norm.y * 100).toFixed(1)}%)`;
  badge.classList.remove('hidden');
  document.getElementById('commentBodyInput').focus();
});

document.getElementById('commentForm')?.addEventListener('submit', async (ev) => {
  ev.preventDefault();
  if (!shareData) return;
  const bodyEl = document.getElementById('commentBodyInput');
  const manualTsEl = document.getElementById('manualTimestampInput');
  const authorEl = document.getElementById('authorNameInput');

  const manualMs = parseManualTimestampMs(manualTsEl.value);
  const autoMs = activePlayer?.capabilities.canReadCurrentTime ? activePlayer.getCurrentTimeMs() : null;
  const timestampMs = manualMs !== null ? manualMs : autoMs;

  await apiFetch(`/v1/shares/${encodeURIComponent(shareData.publicId)}/comments`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      body: bodyEl.value,
      authorName: authorEl.value,
      timestampMs,
      isManualTimestamp: manualMs !== null || !activePlayer?.capabilities.supportsAutoSyncedTimestamps,
      spatialCoordinates: pendingSpatialAnchor,
    }),
  });

  bodyEl.value = '';
  manualTsEl.value = '';
  pendingSpatialAnchor = null;
  document.getElementById('pendingSpatialBadge').classList.add('hidden');
  await loadComments();
});

document.getElementById('taskForm')?.addEventListener('submit', async (ev) => {
  ev.preventDefault();
  if (!shareData) return;
  const titleEl = document.getElementById('taskTitleInput');
  const priorityEl = document.getElementById('taskPrioritySelect');
  await apiFetch(`/v1/shares/${encodeURIComponent(shareData.publicId)}/tasks`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ title: titleEl.value, priority: priorityEl.value }),
  });
  titleEl.value = '';
  await loadTasks();
});

document.querySelectorAll('.tab-btn').forEach((btn) => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab-btn').forEach((b) => b.classList.remove('active'));
    btn.classList.add('active');
    const selected = btn.dataset.tab;
    ['comments', 'questions', 'tasks'].forEach((t) => {
      document.getElementById(`tab-${t}`).classList.toggle('hidden', t !== selected);
    });
  });
});

copyPageLinkBtn?.addEventListener('click', async () => {
  try {
    await navigator.clipboard?.writeText(window.location.href);
    const prev = copyPageLinkBtn.textContent;
    copyPageLinkBtn.textContent = '✓ Link Copied!';
    setTimeout(() => { copyPageLinkBtn.textContent = prev; }, 2000);
  } catch {}
});

window.addEventListener('resize', () => renderSpatialPins(activePlayer?.getCurrentTimeMs?.() || 0));

if (typeof PerformanceObserver !== 'undefined') {
  const obs = new PerformanceObserver((list) => {
    for (const entry of list.getEntries()) {
      if (entry.name.includes('/v1/') && entry.initiatorType === 'video') {
        document.getElementById('zeroBandwidthBadge').textContent = 'WARNING: Video requested from API!';
      }
    }
  });
  try { obs.observe({ entryTypes: ['resource'] }); } catch {}
}

bootstrapViewer();
