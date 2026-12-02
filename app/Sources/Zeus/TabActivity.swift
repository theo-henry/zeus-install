import WebKit

/// Observe the live events already consumed by the Zeus chat and editor pages.
/// The wireframe editor can be a same-origin frame inside the chat, or its own window.
/// The script posts `{type: "tab-activity", kind, background?}` (`TabActivityEvent`):
/// - `done`: a turn of the chat ended, a push ended, or the wireframe editor has a new reply. `background: true` when
///   Claude Code still runs a background shell or task after the turn (its launcher status "shell").
/// - `question`: a question, a permission prompt, or a terminal dialog waits for an answer.
/// - `background-ended`: the background shell of a done chat ended (the status goes from "shell" to "idle").
enum TabActivity {
    static let message = TabActivityEvent.messageType

    static let script = WKUserScript(source: #"""
        (() => {
          if (!["127.0.0.1", "localhost", "[::1]"].includes(location.hostname)) return;
          const chat = window === window.top && /^\/chat\/[^/]+\/?$/.test(location.pathname);
          const editor = /^\/session\/[^/]+\/?$/.test(location.pathname);
          if (!chat && !editor) return;
          const pageID = location.pathname.split("/")[2];

          const bridge = window.webkit?.messageHandlers?.zeusApp;
          if (!bridge) return;
          const post = (kind, background) => bridge.postMessage(
            background ? { type: "tab-activity", kind, background: true } : { type: "tab-activity", kind });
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
            post("question");
          }
          if (chat) {
            let session;
            let turnOpen;
            let dialog;
            let launcher;
            // Claude Code's status "shell": the turn ended, and a background shell or task still runs.
            const shell = () => launcher?.status === "shell";
            // The launcher status can come a moment after the end of the turn in the transcript: the done report waits
            // for it, so that its banner names the background task. A later "shell" status still turns the dot into the ring.
            let doneTimer;
            function turnDone() {
              clearTimeout(doneTimer);
              doneTimer = setTimeout(() => post("done", shell()), 400);
            }
            function launcherChanged(data) {
              const same = data.bound && data.bound === launcher?.bound;
              // The transcript is the usual source of turn changes. While the live chat
              // is out of view or has no transcript, the launcher still reports its work.
              if (turnOpen === undefined && same &&
                  ["busy", "waiting"].includes(launcher.status) && data.status === "idle") post("done");
              if (same && launcher.status !== "shell" && data.status === "shell" && turnOpen !== true) {
                clearTimeout(doneTimer);
                post("done", true);
              }
              if (same && launcher.status === "shell" && data.status === "idle") post("background-ended");
              launcher = { bound: data.bound, status: data.status };
              const next = data.dialog ? JSON.stringify([
                data.dialog.title, data.dialog.body, data.dialog.options?.map(({ label }) => label),
                data.dialog.fields?.map(({ label }) => label),
              ]) : null;
              if (next && next !== dialog) post("question");
              dialog = next;
            }
            function turnChanged(state) {
              if (typeof state?.turnOpen !== "boolean") return;
              if (turnOpen && !state.turnOpen) turnDone();
              if (state.turnOpen) clearTimeout(doneTimer);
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
                if (data.items?.some((item) => item.tone === "push-done" || item.tone === "push-failed")) post("done");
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
              if (incoming !== undefined && next && next !== incoming) post("done");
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
