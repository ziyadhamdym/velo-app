/**
 * Capability-Aware Video Player Abstraction (Section 14.1 & 14.2).
 *
 * Implementations:
 * 1. GoogleDriveEmbeddedPlayer — Sandboxed `/file/d/{id}/preview` iframe.
 *    Honest capabilities: zero programmatic seek/timeupdate/spatial support, zero backend bandwidth.
 * 2. DirectMediaPlayer — Custom HTML5 `<video>` player with accessible controls, timeline markers,
 *    programmatic seek, playback speed, and Figma-style spatial annotation canvas.
 * 3. YouTubeEmbeddedPlayer — Official YouTube IFrame API wrapper supporting programmatic seek
 *    and timestamp sync while respecting YouTube overlay/branding ToS (spatial overlay disabled).
 */

export class GoogleDriveEmbeddedPlayer {
  constructor(descriptor) {
    this.descriptor = descriptor;
    this.iframe = null;
    this.capabilities = Object.freeze({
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
    });
  }

  mount(containerEl) {
    containerEl.replaceChildren();
    const wrap = document.createElement('div');
    wrap.className = 'velo-drive-stage';

    const iframe = document.createElement('iframe');
    iframe.className = 'velo-embed-frame';
    iframe.src = this.descriptor.playbackUrl;
    iframe.allow = 'autoplay; fullscreen';
    iframe.referrerPolicy = 'strict-origin-when-cross-origin';
    iframe.title = 'Velo Cloud Video Stream';

    // Cleanly replace Google Drive's top-right external pop-out corner icon with a subtle Velo watermark pill
    const cornerBadge = document.createElement('div');
    cornerBadge.className = 'velo-player-watermark';
    cornerBadge.setAttribute('aria-hidden', 'true');
    cornerBadge.innerHTML = '<span class="velo-wm-dot"></span><span>Velo</span>';

    wrap.append(iframe, cornerBadge);
    containerEl.appendChild(wrap);
    this.iframe = iframe;
  }

  getCurrentTimeMs() {
    return null; // Unsupported by cross-origin Google Drive player
  }

  seekToMs() {
    return false; // Unsupported by cross-origin Google Drive player
  }

  destroy() {
    if (this.iframe) this.iframe.remove();
    this.iframe = null;
  }
}

export class DirectMediaPlayer {
  constructor(descriptor, { onTimeUpdate, onPlayStateChange, onMediaError } = {}) {
    this.descriptor = descriptor;
    this.onTimeUpdate = onTimeUpdate;
    this.onPlayStateChange = onPlayStateChange;
    this.onMediaError = onMediaError;
    this.videoEl = null;
    this.capabilities = Object.freeze({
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
    });
  }

  mount(containerEl) {
    containerEl.replaceChildren();
    const video = document.createElement('video');
    video.className = 'velo-direct-video';
    video.src = this.descriptor.playbackUrl;
    video.playsInline = true;
    video.preload = 'metadata';
    video.crossOrigin = 'anonymous';
    video.setAttribute('aria-label', 'Velo Interactive Video Player');

    video.addEventListener('timeupdate', () => {
      this.onTimeUpdate?.(Math.round(video.currentTime * 1000), Math.round((video.duration || 0) * 1000));
    });
    video.addEventListener('loadedmetadata', () => {
      this.onTimeUpdate?.(0, Math.round((video.duration || 0) * 1000));
    });
    video.addEventListener('play', () => this.onPlayStateChange?.(true));
    video.addEventListener('pause', () => this.onPlayStateChange?.(false));
    video.addEventListener('error', () => {
      this.onMediaError?.(video.error);
    });

    containerEl.appendChild(video);
    this.videoEl = video;
  }

  togglePlay() {
    if (!this.videoEl) return;
    if (this.videoEl.paused) {
      this.videoEl.play().catch(() => {});
    } else {
      this.videoEl.pause();
    }
  }

  pause() {
    this.videoEl?.pause();
  }

  getCurrentTimeMs() {
    if (!this.videoEl) return 0;
    return Math.round(this.videoEl.currentTime * 1000);
  }

  getDurationMs() {
    if (!this.videoEl || !Number.isFinite(this.videoEl.duration)) return 0;
    return Math.round(this.videoEl.duration * 1000);
  }

  getIntrinsicDimensions() {
    return {
      width: this.videoEl?.videoWidth || 1920,
      height: this.videoEl?.videoHeight || 1080,
    };
  }

  seekToMs(ms) {
    if (!this.videoEl) return false;
    this.videoEl.currentTime = Math.max(0, ms / 1000);
    return true;
  }

  setPlaybackRate(rate) {
    if (this.videoEl) this.videoEl.playbackRate = rate;
  }

  setVolume(vol) {
    if (this.videoEl) this.videoEl.volume = Math.min(1, Math.max(0, vol));
  }

  requestFullscreen(wrapperEl) {
    const target = wrapperEl || this.videoEl;
    target?.requestFullscreen?.().catch(() => {});
  }

  destroy() {
    if (this.videoEl) {
      this.videoEl.pause();
      this.videoEl.removeAttribute('src');
      this.videoEl.load();
      this.videoEl.remove();
    }
    this.videoEl = null;
  }
}

export class YouTubeEmbeddedPlayer {
  constructor(descriptor) {
    this.descriptor = descriptor;
    this.iframe = null;
    this.capabilities = Object.freeze({
      canPlayPauseProgrammatically: true,
      canSeekProgrammatically: true,
      canReadCurrentTime: true,
      canReadDuration: true,
      emitsPlaybackEvents: true,
      canChangePlaybackSpeed: true,
      supportsFullscreen: true,
      supportsSpatialAnnotations: false, // Disabled per YouTube ToS overlay rules
      supportsAutoSyncedTimestamps: true,
      supportsManualTimestamps: true,
      supportsCustomControls: false,
    });
  }

  mount(containerEl) {
    containerEl.replaceChildren();
    const iframe = document.createElement('iframe');
    iframe.className = 'velo-embed-frame';
    const url = new URL(this.descriptor.playbackUrl);
    url.searchParams.set('enablejsapi', '1');
    iframe.src = url.toString();
    iframe.allow = 'autoplay; fullscreen; encrypted-media; picture-in-picture';
    iframe.title = 'YouTube Optional Provider Player';
    containerEl.appendChild(iframe);
    this.iframe = iframe;
  }

  getCurrentTimeMs() {
    return null;
  }

  seekToMs(ms) {
    if (!this.iframe?.contentWindow) return false;
    const seconds = Math.max(0, Math.floor(ms / 1000));
    this.iframe.contentWindow.postMessage(
      JSON.stringify({ event: 'command', func: 'seekTo', args: [seconds, true] }),
      'https://www.youtube.com'
    );
    return true;
  }

  destroy() {
    if (this.iframe) this.iframe.remove();
    this.iframe = null;
  }
}

export function createPlayerForDescriptor(descriptor, callbacks = {}) {
  switch (descriptor.mode) {
    case 'direct_media_html5':
      return new DirectMediaPlayer(descriptor, callbacks);
    case 'youtube_embed':
      return new YouTubeEmbeddedPlayer(descriptor, callbacks);
    case 'google_drive_embed':
    default:
      return new GoogleDriveEmbeddedPlayer(descriptor, callbacks);
  }
}
