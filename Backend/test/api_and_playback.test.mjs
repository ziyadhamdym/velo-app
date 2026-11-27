import test from 'node:test';
import assert from 'node:assert/strict';
import { openMetadataDatabase } from '../src/db.mjs';
import { createVeloApp } from '../src/app.mjs';
import {
  containedVideoRect,
  formatMilliseconds,
  normalizeContainerPoint,
  parseManualTimestampMs,
  projectNormalizedAnchor,
} from '../public/js/spatial.mjs';
import { createPlayerForDescriptor } from '../public/js/players.mjs';

function makeClient(app) {
  return async function request(method, url, { token, viewerSession, headers = {}, json, rawBody } = {}) {
    const reqHeaders = { ...headers };
    if (token) reqHeaders['Authorization'] = `Bearer ${token}`;
    if (viewerSession) reqHeaders['X-Viewer-Session'] = viewerSession;
    let bodyBuf = rawBody || Buffer.alloc(0);
    if (json !== undefined) {
      reqHeaders['Content-Type'] = 'application/json';
      bodyBuf = Buffer.from(JSON.stringify(json), 'utf8');
    }
    const res = await app.handleRequest({
      method,
      url,
      headers: reqHeaders,
      rawBody: bodyBuf,
    });
    const isJson = (res.headers['Content-Type'] || '').includes('application/json');
    return {
      status: res.statusCode,
      headers: res.headers,
      data: isJson ? JSON.parse(res.body.toString('utf8')) : res.body.toString('utf8'),
    };
  };
}

test('Critical Cost & Security Test: Backend rejects video/audio uploads and large binary payloads with 0 video bytes relayed', async () => {
  const db = openMetadataDatabase(':memory:');
  const app = createVeloApp(db);
  const req = makeClient(app);

  const mp4Attempt = await req('POST', '/v1/recordings', {
    token: 'velo_own_ownerAlphaSecretToken123',
    headers: { 'Content-Type': 'video/mp4' },
    rawBody: Buffer.alloc(1024, 0x11),
  });
  assert.equal(mp4Attempt.status, 415);
  assert.equal(mp4Attempt.data.error, 'MEDIA_PAYLOAD_FORBIDDEN');

  const multipartAttempt = await req('POST', '/v1/recordings', {
    token: 'velo_own_ownerAlphaSecretToken123',
    headers: { 'Content-Type': 'multipart/form-data; boundary=xyz' },
    rawBody: Buffer.from('--xyz--'),
  });
  assert.equal(multipartAttempt.status, 415);

  const oversizedAttempt = await req('POST', '/v1/recordings', {
    token: 'velo_own_ownerAlphaSecretToken123',
    headers: { 'Content-Type': 'application/json' },
    rawBody: Buffer.alloc(70 * 1024, 0x41),
  });
  assert.equal(oversizedAttempt.status, 413);

  const health = await req('GET', '/v1/health');
  assert.equal(health.status, 200);
  assert.equal(health.data.metrics.videoBytesRelayed, 0);
  assert.equal(health.data.metrics.mediaUploadAttemptsBlocked, 2);
});

test('Recording lifecycle, idempotency, SSRF/credential leak rejection, IDOR authorization, and stable versioned share links', async () => {
  const db = openMetadataDatabase(':memory:');
  const app = createVeloApp(db);
  const req = makeClient(app);

  const ownerA = 'velo_own_ownerAlphaSecretToken123';
  const ownerB = 'velo_own_ownerBravoSecretToken456';

  // Reject playback URLs containing leaked OAuth access_token
  const leakedTokenAttempt = await req('POST', '/v1/recordings', {
    token: ownerA,
    json: {
      title: 'Leaky URL',
      providerType: 'google_drive',
      providerFileId: 'file_1',
      playbackMode: 'google_drive_embed',
      playbackUrl: 'https://drive.google.com/file/d/file_1/preview?access_token=secret123',
    },
  });
  assert.equal(leakedTokenAttempt.status, 400);

  // Reject SSRF metadata IP
  const ssrfAttempt = await req('POST', '/v1/recordings', {
    token: ownerA,
    json: {
      title: 'SSRF',
      providerType: 's3_compatible',
      providerFileId: 'file_2',
      playbackMode: 'direct_media_html5',
      playbackUrl: 'https://169.254.169.254/latest/meta-data/',
    },
  });
  assert.equal(ssrfAttempt.status, 400);

  // Idempotent create
  const create1 = await req('POST', '/v1/recordings', {
    token: ownerA,
    headers: { 'Idempotency-Key': 'idem-key-1' },
    json: {
      clientRecordingId: 'mac-uuid-1',
      title: 'Architecture Walkthrough',
      providerType: 'google_drive',
      providerFileId: '1DriveFileIdAbc',
      playbackMode: 'google_drive_embed',
      playbackUrl: 'https://drive.google.com/file/d/1DriveFileIdAbc/preview',
      durationSeconds: 92.4,
      width: 2560,
      height: 1440,
      version: 1,
    },
  });
  assert.equal(create1.status, 201);

  const createDuplicate = await req('POST', '/v1/recordings', {
    token: ownerA,
    headers: { 'Idempotency-Key': 'idem-key-1' },
    json: { title: 'Different', providerFileId: 'other', playbackUrl: 'https://drive.google.com/file/d/other/preview' },
  });
  assert.equal(createDuplicate.data.id, create1.data.id);

  // IDOR check: Owner B cannot modify or share Owner A's recording
  const idorPatch = await req('PATCH', `/v1/recordings/${create1.data.id}`, {
    token: ownerB,
    json: { title: 'Hijacked' },
  });
  assert.equal(idorPatch.status, 403);

  // Default private share link blocks anonymous viewers, allows Owner A
  const privShare = await req('POST', `/v1/recordings/${create1.data.id}/share`, {
    token: ownerA,
    json: { visibility: 'private' },
  });
  assert.equal(privShare.status, 201);
  const publicId = privShare.data.publicId;

  const anonPrivateView = await req('GET', `/v1/shares/${publicId}`);
  assert.equal(anonPrivateView.status, 403);
  assert.equal(anonPrivateView.data.viewerState, 'private_recording');

  const ownerPrivateView = await req('GET', `/v1/shares/${publicId}`, { token: ownerA });
  assert.equal(ownerPrivateView.status, 200);

  // Switch to anyone_with_link while preserving the SAME publicId
  const pubShare = await req('POST', `/v1/recordings/${create1.data.id}/share`, {
    token: ownerA,
    json: { visibility: 'anyone_with_link', rotatePublicId: false },
  });
  assert.equal(pubShare.data.publicId, publicId);

  const anonPublicView = await req('GET', `/v1/shares/${publicId}`);
  assert.equal(anonPublicView.status, 200);
  assert.equal(anonPublicView.data.playbackDescriptor.capabilities.supportsSpatialAnnotations, false);
  // Ensure private owner identifiers are never exposed in public share response
  assert.equal(anonPublicView.data.owner_id, undefined);

  // Replace underlying recording (version 2) while retaining the same branded publicId
  await req('POST', '/v1/recordings', {
    token: ownerA,
    json: {
      clientRecordingId: 'mac-uuid-1',
      title: 'Architecture Walkthrough (Updated)',
      providerType: 'google_drive',
      providerFileId: '1DriveFileIdAbc',
      playbackMode: 'google_drive_embed',
      playbackUrl: 'https://drive.google.com/file/d/1DriveFileIdAbc/preview',
      durationSeconds: 78.0,
      width: 2560,
      height: 1440,
      version: 2,
    },
  });

  const v2View = await req('GET', `/v1/shares/${publicId}`);
  assert.equal(v2View.data.version, 2);
  assert.equal(v2View.data.title, 'Architecture Walkthrough (Updated)');
});

test('Interactive Collaboration: Capability-gated spatial comments, manual vs synced timestamps, polls, and tasks', async () => {
  const db = openMetadataDatabase(':memory:');
  const app = createVeloApp(db);
  const req = makeClient(app);
  const owner = 'velo_own_collabOwnerToken999';

  // 1. Google Drive Embed recording MUST reject spatial annotations honestly
  const driveRec = await req('POST', '/v1/recordings', {
    token: owner,
    json: {
      title: 'Drive Recording',
      providerType: 'google_drive',
      providerFileId: 'drv1',
      playbackMode: 'google_drive_embed',
      playbackUrl: 'https://drive.google.com/file/d/drv1/preview',
    },
  });
  const driveShare = await req('POST', `/v1/recordings/${driveRec.data.id}/share`, {
    token: owner,
    json: { visibility: 'anyone_with_link' },
  });

  const illegalSpatial = await req('POST', `/v1/shares/${driveShare.data.publicId}/comments`, {
    viewerSession: 'guest_1',
    json: { body: 'Fake spatial pin', spatialCoordinates: { x: 0.4, y: 0.5 } },
  });
  assert.equal(illegalSpatial.status, 400);
  assert.equal(illegalSpatial.data.error, 'UNSUPPORTED_PLAYER_CAPABILITY');

  // Manual timestamp comment succeeds on Drive recording
  const driveComment = await req('POST', `/v1/shares/${driveShare.data.publicId}/comments`, {
    viewerSession: 'guest_1',
    json: { body: 'Great point here', authorName: 'Sara', timestampMs: 84000 },
  });
  assert.equal(driveComment.status, 201);
  assert.equal(driveComment.data.isManualTimestamp, true);

  // Guest 2 cannot delete Guest 1's comment, but Owner CAN resolve/delete
  const unauthorizedDelete = await req('DELETE', `/v1/comments/${driveComment.data.id}`, {
    viewerSession: 'guest_2',
  });
  assert.equal(unauthorizedDelete.status, 403);

  // 2. Direct HTML5 Media recording supports full normalized spatial annotations
  const directRec = await req('POST', '/v1/recordings', {
    token: owner,
    json: {
      title: 'Direct CORS Recording',
      providerType: 's3_compatible',
      providerFileId: 's3_obj_1',
      playbackMode: 'direct_media_html5',
      playbackUrl: 'https://cdn.example.com/recordings/demo.mp4',
    },
  });
  const directShare = await req('POST', `/v1/recordings/${directRec.data.id}/share`, {
    token: owner,
    json: { visibility: 'anyone_with_link' },
  });

  const spatialComment = await req('POST', `/v1/shares/${directShare.data.publicId}/comments`, {
    viewerSession: 'guest_1',
    json: {
      body: 'Align this button padding',
      timestampMs: 14200,
      spatialCoordinates: { x: 0.25, y: 0.75, width: 0.1, height: 0.08 },
    },
  });
  assert.equal(spatialComment.status, 201);
  assert.deepEqual(spatialComment.data.spatialAnchor, { x: 0.25, y: 0.75, width: 0.1, height: 0.08 });

  // Interactive Approval Poll & Voting
  const poll = await req('POST', `/v1/shares/${directShare.data.publicId}/questions`, {
    token: owner,
    json: {
      questionType: 'approval_request',
      title: 'Is this UI ready to ship?',
      options: ['Ship It', 'Needs Polish'],
      timestampMs: 30000,
    },
  });
  assert.equal(poll.status, 201);
  const shipOptId = poll.data.options[0].id;

  const vote = await req('POST', `/v1/questions/${poll.data.id}/responses`, {
    viewerSession: 'guest_1',
    json: { optionId: shipOptId },
  });
  assert.equal(vote.status, 201);
  assert.equal(vote.data.totalResponses, 1);
  assert.equal(vote.data.options[0].voteCount, 1);

  // Actionable Tasks
  const taskRes = await req('POST', `/v1/shares/${directShare.data.publicId}/tasks`, {
    token: owner,
    json: {
      title: 'Adjust button horizontal padding to 16pt',
      priority: 'high',
      relatedCommentId: spatialComment.data.id,
      timestampMs: 14200,
    },
  });
  assert.equal(taskRes.status, 201);

  const completeRes = await req('PATCH', `/v1/tasks/${taskRes.data.id}`, {
    token: owner,
    json: { status: 'completed' },
  });
  assert.equal(completeRes.data.status, 'completed');

  // Verify Branded Web Viewer Shell (/v/:id and /velo/:id) & CSP headers
  const viewerHtml = await req('GET', `/v/${directShare.data.publicId}`);
  assert.equal(viewerHtml.status, 200);
  assert.ok(viewerHtml.headers['Content-Security-Policy'].includes('https://drive.google.com'));
  assert.ok(viewerHtml.data.includes('0 Video Bytes via Velo'));

  const brandedVeloHtml = await req('GET', `/velo/${directShare.data.publicId}`);
  assert.equal(brandedVeloHtml.status, 200);
  assert.ok(brandedVeloHtml.data.includes('Velo'));
});

test('Web Player & Spatial Coordinate modules preserve accuracy across aspect ratios', () => {
  const drivePlayer = createPlayerForDescriptor({
    mode: 'google_drive_embed',
    playbackUrl: 'https://drive.google.com/file/d/abc/preview',
  });
  assert.equal(drivePlayer.capabilities.supportsSpatialAnnotations, false);
  assert.equal(drivePlayer.seekToMs(5000), false);

  const directPlayer = createPlayerForDescriptor({
    mode: 'direct_media_html5',
    playbackUrl: 'https://cdn.example.com/a.mp4',
  });
  assert.equal(directPlayer.capabilities.supportsSpatialAnnotations, true);

  const rect = containedVideoRect(1000, 1000, 1920, 1080);
  assert.equal(rect.width, 1000);
  assert.equal(rect.height, 562.5);
  assert.equal(normalizeContainerPoint(500, 50, 1000, 1000, 1920, 1080), null);

  const center = normalizeContainerPoint(500, 500, 1000, 1000, 1920, 1080);
  assert.ok(Math.abs(center.x - 0.5) < 1e-6);
  assert.ok(Math.abs(center.y - 0.5) < 1e-6);

  const projected = projectNormalizedAnchor({ x: 0.5, y: 0.5 }, 1000, 1000, 1920, 1080);
  assert.equal(projected.left, 500);
  assert.equal(projected.top, 500);

  assert.equal(formatMilliseconds(125000), '02:05');
  assert.equal(parseManualTimestampMs('02:05'), 125000);
});
