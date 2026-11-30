import WebKit

/// Observe the live events already consumed by the Zeus chat and editor pages.
/// The wireframe editor can be a same-origin frame inside the chat, or its own window.
enum TabActivity {
    static let message = "tab-activity"

    static let script = WKUserScript(source: #"""
        (() => {
          if (!["127.0.0.1", "localhost", "[::1]"].includes(location.hostname)) return;
          const chat = window === window.top && /^\/chat\/[^/]+\/?$/.test(location.pathname);
          const editor = /^\/session\/[^/]+\/?$/.test(location.pathname);
          if (!chat && !editor) return;
          const pageID = location.pathname.split("/")[2];

          const bridge = window.webkit?.messageHandlers?.zeusApp;
          if (!bridge) return;
          const mark = () => bridge.postMessage("tab-activity");
          const listen = (stream, type, receive) => stream.addEventListener(type, (event) => {
            let data;
            try { data = JSON.parse(event.data); } catch { return; }
            if (data && typeof data === "object") receive(data);
          });

          // Keep the page's own connection and listeners. Opening another connection would
          // register another chat page or editor client on the server.
          const observe = (name, attach) => {
            const original = window[name];
            window[name] = new Proxy(original, {
              construct(target, args, newTarget) {
                const stream = Reflect.construct(target, args, newTarget);
                attach(stream);
                return stream;
              },
            });
          };

          const questions = new Set();
          function questionOpened({ id }) {
            if (typeof id !== "string" || questions.has(id)) return;
            questions.add(id);
            mark();
          }
          if (chat) {
            let session;
            let turnOpen;
            let dialog;
            let launcher;
            function launcherChanged(data) {
              // The transcript is the usual source of turn changes. While the live chat
              // is out of view or has no transcript, the launcher still reports its work.
              if (turnOpen === undefined && data.bound && data.bound === launcher?.bound &&
                  ["busy", "waiting"].includes(launcher.status) && data.status === "idle") mark();
              launcher = { bound: data.bound, status: data.status };
              const next = data.dialog ? JSON.stringify([
                data.dialog.title, data.dialog.body, data.dialog.options?.map(({ label }) => label),
                data.dialog.fields?.map(({ label }) => label),
              ]) : null;
              if (next && next !== dialog) mark();
              dialog = next;
            }
            function turnChanged(state) {
              if (typeof state?.turnOpen !== "boolean") return;
              if (turnOpen && !state.turnOpen) mark();
              turnOpen = state.turnOpen;
            }
            observe("EventSource", (stream) => {
              const url = new URL(stream.url);
              if (url.origin !== location.origin || url.pathname !== `/api/chat/l/${pageID}/events`) return;
              listen(stream, "snapshot", (data) => {
                const live = data.session?.live ? data.session.session_id : null;
                if (live !== session) turnOpen = undefined;
                session = live;
                if (session) turnChanged(data.state);
                if (data.launcher) launcherChanged(data.launcher);
              });
              listen(stream, "conversation", (data) => {
                if (session && data.session_id === session) turnChanged(data.state);
              });
              listen(stream, "items", (data) => {
                if (data.items?.some((item) => item.tone === "push-done" || item.tone === "push-failed")) mark();
              });
              listen(stream, "launcher", launcherChanged);
              listen(stream, "question", questionOpened);
              listen(stream, "question-closed", ({ id }) => questions.delete(id));
            });
          }

          if (editor) {
            let incoming;
            let revision = -1;
            function chatChanged(chat, nextRevision) {
              if (!Array.isArray(chat)) return;
              if (Number.isSafeInteger(nextRevision)) {
                if (nextRevision < revision) return;
                revision = nextRevision;
              }
              const last = chat.findLast((entry) => entry?.role === "agent" || entry?.role === "editor");
              // A transcript sync also happens when an existing message gets a receipt or usage.
              const next = last ? JSON.stringify([last.role, last.at, last.kind, last.text]) : null;
              if (incoming !== undefined && next && next !== incoming) mark();
              incoming = next;
            }
            function receive({ type, data }) {
              if (!data || typeof data !== "object") return;
              if (type === "chat-sync") {
                chatChanged(data.chat, data.chat_revision);
              } else if (type === "question") {
                questionOpened(data);
              } else if (type === "question-closed") {
                questions.delete(data.id);
              }
            }
            observe("WebSocket", (stream) => {
              const url = new URL(stream.url);
              if (url.host !== location.host || url.pathname !== "/events/" + pageID) return;
              if (incoming === undefined) {
                const boot = document.getElementById("lavish-session");
                try {
                  const { initialChat, initialChatRevision } = JSON.parse(boot?.textContent || "{}");
                  chatChanged(initialChat, initialChatRevision);
                } catch { /* The first transcript event supplies the baseline if boot data is absent. */ }
              }
              listen(stream, "message", receive);
            });
          }
        })();
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: false)
}
