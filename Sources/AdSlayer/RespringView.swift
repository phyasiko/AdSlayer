//
//  RespringView.swift
//  AdSlayer
//
//  One-tap respring (SpringBoard restart) from a sandboxed app.
//
//  Context / horizontal comparison:
//    * A sandboxed self-signed app has NO process-control entitlement, so
//      `killall SpringBoard` / `posix_spawn` cannot work.
//    * Erosion's `Handlers/Global/Respring.swift` uses a WebKit pressure
//      payload (originally by @neonmodder123, Swift port by @skadz108),
//      but sets `WKWebpagePreferences().allowsContentJavaScript = true` on a
//      discarded temporary object — JavaScript stays disabled there.
//    * GestaltEdit's `NeoSpringView.swift` fixes that via
//      `configuration.defaultWebpagePreferences.allowsContentJavaScript = true`,
//      adds a black overlay + 250 ms delay + non-persistent data store.
//
//  This implementation follows the corrected GestaltEdit approach. It is a
//  user-space WebKit rendering-pressure mechanism, NOT a stable Apple API:
//  it may fail silently on a future iOS version, and it terminates every app
//  including AdSlayer itself. The UI must confirm before invoking it.
//

import SwiftUI
import WebKit

struct RespringSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var startsRespring = false

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 12) {
                ProgressView().tint(.white)
                Text("正在注销设备，请稍候…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
            }

            if startsRespring {
                RespringWebView()
                    .brightness(-1)
            }

            // 用户空间压力机制并非稳定 API：若 future iOS 不再触发 respring，
            // 给用户一个退出通道，避免停在黑屏。
            VStack {
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.trailing, 20)
                        .padding(.top, 12)
                }
                Spacer()
            }
        }
        .ignoresSafeArea()
        .task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            startsRespring = true
        }
    }
}

private struct RespringWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString(Self.document, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    /// Outer document loads a sandboxed iframe (no allow-same-origin) so the
    /// payload runs in an opaque origin with no access to app data.
    /// `<\/script>` keeps the inner closing tag from terminating the outer
    /// script when Swift delivers this string through `loadHTMLString`.
    private static let document = #"""
    <!DOCTYPE html>
    <html>
      <body>
        <iframe id="frame" srcdoc="" sandbox="allow-forms allow-modals allow-orientation-lock allow-pointer-lock allow-popups allow-presentation allow-scripts"></iframe>
        <script>
          const frame = document.getElementById('frame');
          const payload = `
            <html>
              <body>
                <script>
                  const container = document.createElement('div');
                  container.style.cssText = 'perspective: 1px; perspective-origin: 9999999% 9999999%;';
                  document.body.appendChild(container);

                  for (let i = 0; i < 500; i++) {
                    const layer = document.createElement('div');
                    layer.style.cssText = 'position: absolute; width: 100vw; height: 100vh; backdrop-filter: blur(100px); -webkit-backdrop-filter: blur(100px); transform: translate3d(100000px, 100000px, ' + i + 'px) rotateY(90deg);';
                    container.appendChild(layer);
                  }

                  setInterval(() => {
                    navigator.share({ title: 'R', text: 'R'.repeat(100000) }).catch(() => {});
                    const bytes = new Uint8Array(1024 * 1024 * 10);
                    crypto.getRandomValues(bytes);
                  }, 0);
                <\/script>
              </body>
            </html>
          `;
          frame.srcdoc = payload;
        </script>
      </body>
    </html>
    """#
}
