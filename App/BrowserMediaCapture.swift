import WebKit

struct BrowserCapturePair {
    let directory: URL
    let name: String
    let origin: URL
}

enum BrowserMediaCapture {
    static func script() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    // Keep only a small initialization prefix while idle. Media bytes are retained only after
    // the user starts a capture, until it is saved or discarded.
    private static let source = #"""
    (() => {
      const blobs = new Map();
      const sources = new Map();
      const sourceTracks = new WeakMap();
      const makeURL = URL.createObjectURL;
      const revokeURL = URL.revokeObjectURL;
      const maxCapture = 96 * 1024 * 1024;
      let recording;
      let prepared;
      let protectedPlayback = false;

      document.addEventListener("encrypted", () => {
        protectedPlayback = true;
        prepared = undefined;
        if (recording) {
          recording.tracks.clear();
          recording.error = "页面正在播放受保护的媒体。";
        }
      }, true);

      URL.createObjectURL = function (object) {
        const url = makeURL.call(URL, object);
        if (object instanceof Blob && /^(audio|video)\//i.test(object.type)) {
          if (blobs.size < 60) blobs.set(url, object.type);
          postMedia(url, "fileBlob");
        } else if (sourceTracks.has(object) || ["MediaSource", "ManagedMediaSource"].includes(object?.constructor?.name)) {
          try {
            if (sources.size < 24) {
              tapSource(object);
              sources.set(url, object);
              postMedia(url, "mseBlob");
            }
          } catch (_) {}
        }
        return url;
      };

      URL.revokeObjectURL = function (url) {
        blobs.delete(String(url));
        sources.delete(String(url));
        return revokeURL.call(URL, url);
      };

      function postMedia(url, kind) {
        try { window.webkit.messageHandlers.sniff.postMessage({url, kind}); } catch (_) {}
      }

      function inspect(bytes) {
        const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        let offset = 0;
        let initEnd = 0;
        let media = false;
        while (offset + 8 <= bytes.length) {
          const size = view.getUint32(offset);
          if (size < 8 || size > bytes.length - offset) break;
          const type = view.getUint32(offset + 4);
          if (type === 0x6d6f6f76) initEnd = offset + size; // moov
          if (type === 0x6d6f6f66) media = true;             // moof
          offset += size;
        }
        return { initEnd, media };
      }

      function tapSource(source) {
        if (sourceTracks.has(source)) return;
        const add = source.addSourceBuffer;
        const tracks = new Set();
        Object.defineProperty(source, "addSourceBuffer", {
          configurable: true, writable: true,
          value: function (mime) {
            const buffer = add.apply(this, arguments);
            const track = { mime: String(mime), init: null };
            tracks.add(track);
            try { tapBuffer(buffer, source, track); } catch (_) {}
            return buffer;
          }
        });
        sourceTracks.set(source, tracks);
      }

      function tapBuffer(buffer, source, track) {
        if (!/^(video|audio)\/mp4(?:;|$)/i.test(track.mime)) return;
        const append = buffer.appendBuffer;
        Object.defineProperty(buffer, "appendBuffer", {
          configurable: true, writable: true,
          value: function (data) {
            // WebKit may take ownership of an ArrayBuffer inside appendBuffer.
            // Inspect and copy it before the native call can detach the buffer.
            try { capture(source, track, data); } catch (_) {}
            try {
              return append.apply(this, arguments);
            } catch (error) {
              if (recording?.source === source) recording.error = "播放器未能接收这一段视频。";
              throw error;
            }
          }
        });
      }

      function capture(source, track, data) {
        const bytes = ArrayBuffer.isView(data)
          ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : new Uint8Array(data);
        const { initEnd, media } = inspect(bytes);
        if (initEnd && initEnd <= 512 * 1024) track.init = bytes.slice(0, initEnd);
        if (!recording || recording.source !== source || recording.error) return;
        if (!media || !track.init) return;
        let recordings = recording.tracks.get(track);
        if (recordings && (track.init.length !== recordings.init.length ||
            !recordings.init.every((v, i) => track.init[i] === v))) {
          recording.error = "捕获期间媒体轨道已切换，请固定画质后重试。";
          return;
        }
        const fragment = bytes.subarray(initEnd);
        const additional = fragment.length + (recordings ? 0 : track.init.length);
        if (recording.total + additional > maxCapture) recording.full = true;
        if (recording.full) return;
        if (!recordings) {
          recordings = {init: track.init, parts: [track.init]};
          recording.tracks.set(track, recordings);
        }
        recordings.parts.push(fragment.slice());
        recording.total += additional;
      }

      function supportedTracks(tracks) {
        const entries = [...tracks];
        return entries.filter(track => /^video\/mp4(?:;|$)/i.test(track.mime)).length === 1 &&
               entries.filter(track => /^audio\/mp4(?:;|$)/i.test(track.mime)).length === entries.length - 1 &&
               entries.length <= 2;
      }

      function download(url, name) {
        const link = document.createElement("a");
        link.href = url;
        link.download = name;
        document.body.append(link);
        link.click();
        link.remove();
      }

      function isProtected() {
        return protectedPlayback || Array.from(document.querySelectorAll("video,audio")).some(media => media.mediaKeys);
      }

      window.__fileDeckMediaChunk = async (track, offset, count) => {
        if (isProtected() || !prepared || !["video", "audio"].includes(track) ||
            !Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(count) || count < 1 ||
            count > 384 * 1024 || offset + count > prepared[track].size) return null;
        const bytes = new Uint8Array(await prepared[track].slice(offset, offset + count).arrayBuffer());
        let raw = "";
        for (let i = 0; i < bytes.length; i += 8192) {
          raw += String.fromCharCode(...bytes.subarray(i, i + 8192));
        }
        return btoa(raw);
      };

      window.__fileDeckMediaAction = (command, url) => {
        if (command === "cancel") {
          recording = undefined;
          prepared = undefined;
          return "";
        }
        if (isProtected()) {
          recording = undefined;
          return "页面正在播放受保护的媒体。";
        }
        const caption = (document.title || "网页媒体").slice(0, 90).replace(/[\\/:*?"<>|]/g, "_");
        if (command === "blob") {
          const mime = blobs.get(url);
          if (!mime) return "媒体已失效，请在当前页面重新播放后再试。";
          const ext = {"video/mp4":"mp4","video/webm":"webm","video/quicktime":"mov","audio/mpeg":"mp3",
                       "audio/mp4":"m4a","audio/wav":"wav","audio/ogg":"ogg"}[mime.split(";")[0]];
          download(url, ext ? caption + "." + ext : caption);
          return "";
        }
        if (command === "start") {
          const source = sources.get(url);
          if (!source) return "视频流已失效，请在当前页面重新播放后再试。";
          const tracks = sourceTracks.get(source);
          if (tracks?.size && !supportedTracks(tracks)) return "该播放器的轨道布局暂不支持。";
          recording = {source, tracks: new Map(), total: 0, full: false};
          return "";
        }
        if (command === "save") {
          const saved = recording;
          recording = undefined;
          if (saved?.error) return saved.error;
          if (!saved) return "请先开始捕获。";
          const tracks = sourceTracks.get(saved.source);
          if (!tracks?.size) return "这个播放器没有提供可捕获的 MP4 轨道。";
          if (!supportedTracks(tracks)) return "该播放器的轨道布局暂不支持。";
          const ordered = [...tracks];
          const video = ordered.find(track => /^video\/mp4(?:;|$)/i.test(track.mime));
          const audio = ordered.find(track => /^audio\/mp4(?:;|$)/i.test(track.mime));
          if (!video.init || (audio && !audio.init)) return "没有拿到 MP4 初始化段，请从视频开头启动捕获。";
          const videoCapture = saved.tracks.get(video);
          const audioCapture = audio && saved.tracks.get(audio);
          if (!videoCapture || (audio && !audioCapture)) return "音视频分片还未齐全，请继续播放一段再保存。";
          const name = caption + (saved.full ? "（截取）" : "") + ".mp4";
          const videoBlob = new Blob(videoCapture.parts, {type: "video/mp4"});
          if (audioCapture) {
            prepared = {video: videoBlob, audio: new Blob(audioCapture.parts, {type: "audio/mp4"})};
            return {name, video: prepared.video.size, audio: prepared.audio.size};
          }
          const local = makeURL.call(URL, videoBlob);
          download(local, name);
          setTimeout(() => revokeURL.call(URL, local), 120000);
          return "";
        }
        return "无法处理此媒体。";
      };
    })();
    """#
}
