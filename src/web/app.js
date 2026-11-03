(() => {
  "use strict";

  const MAX_HISTORY_TURNS = 10;
  const SQL_PREFIX = "/sql ";
  const SUGGESTIONS = [
    "Who are the top players on the leaderboard?",
    "Which heroes win the most games?",
    "How many players are on the leaderboard?",
  ];

  const state = {
    authEnabled: false,
    user: null,
    history: [],
    busy: false,
    chatWired: false,
  };

  const ui = {
    authView: document.getElementById("auth-view"),
    app: document.getElementById("app"),
    log: document.getElementById("log"),
    form: document.getElementById("composer"),
    input: document.getElementById("input"),
    send: document.getElementById("send"),
    suggestions: document.getElementById("suggestions"),
    newChat: document.getElementById("new-chat"),
    currentUser: document.getElementById("current-user"),
    invitesButton: document.getElementById("invites-button"),
    logoutButton: document.getElementById("logout-button"),
    invitesDialog: document.getElementById("invites-dialog"),
  };

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function textInput(type, name, label, autocomplete) {
    const input = el("input");
    input.type = type;
    input.name = name;
    input.required = true;
    input.autocomplete = autocomplete || "off";
    return { input, label };
  }

  function field(labelText, input) {
    const wrap = el("label", "field");
    wrap.append(el("span", null, labelText), input);
    return wrap;
  }

  function link(href, text) {
    const a = el("a", null, text);
    a.href = href;
    return a;
  }

  function setError(node, message) {
    node.textContent = message || "";
    node.classList.toggle("hidden", !message);
  }

  function formatDate(seconds) {
    return new Date(seconds * 1000).toLocaleString(undefined, {
      year: "numeric",
      month: "short",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
    });
  }

  async function api(path, options = {}) {
    const response = await fetch(path, {
      credentials: "same-origin",
      ...options,
      headers: { "content-type": "application/json", ...(options.headers || {}) },
    });
    const data = await response.json().catch(() => ({ error: `HTTP ${response.status}` }));
    if (!response.ok) {
      const error = new Error(data.error || `HTTP ${response.status}`);
      error.status = response.status;
      throw error;
    }
    return data;
  }

  // ---- App shell -----------------------------------------------------------

  function enterApp(user) {
    state.user = user;
    ui.authView.classList.add("hidden");
    ui.app.classList.remove("hidden");

    const signedIn = Boolean(user);
    ui.currentUser.textContent = signedIn ? user.username : "";
    ui.currentUser.classList.toggle("hidden", !signedIn);
    ui.logoutButton.classList.toggle("hidden", !state.authEnabled);
    ui.invitesButton.classList.toggle("hidden", !(signedIn && user.is_admin));

    if (!state.chatWired) {
      wireChat();
      state.chatWired = true;
    }
    if (window.location.pathname !== "/" || window.location.search) {
      window.history.replaceState({}, "", "/");
    }
    ui.input.focus();
  }

  function showAuth() {
    ui.app.classList.add("hidden");
    ui.authView.classList.remove("hidden");
  }

  // ---- Login and signup ----------------------------------------------------

  function authCard(title, subtitle) {
    const card = el("section", "auth-card");
    card.append(el("p", "auth-sigil", "☠"), el("h2", null, title), el("p", "auth-subtitle", subtitle));
    return card;
  }

  function showLogin(message) {
    showAuth();
    const card = authCard("Sign in", "Totenschloss is invite-only. Sign in to continue.");
    const form = el("form", "auth-form");

    const username = textInput("text", "username", "Username", "username");
    const password = textInput("password", "password", "Password", "current-password");
    username.input.maxLength = 32;
    password.input.maxLength = 128;

    const error = el("p", "form-error hidden");
    setError(error, message);

    const submit = el("button", "primary", "Sign in");
    submit.type = "submit";

    form.append(
      field("Username", username.input),
      field("Password", password.input),
      error,
      submit,
    );

    form.addEventListener("submit", async (event) => {
      event.preventDefault();
      setError(error, "");
      submit.disabled = true;
      submit.textContent = "Signing in…";
      try {
        const result = await api("/api/auth/login", {
          method: "POST",
          body: JSON.stringify({
            username: username.input.value.trim(),
            password: password.input.value,
          }),
        });
        enterApp(result.user);
      } catch (err) {
        setError(error, err.message);
      } finally {
        submit.disabled = false;
        submit.textContent = "Sign in";
      }
    });

    const hint = el("p", "auth-hint");
    hint.append("Have an invite? ", link("/signup", "Create an account"), ".");
    card.append(form, hint);
    ui.authView.replaceChildren(card);
    username.input.focus();
  }

  function showSignup(inviteCode) {
    showAuth();
    const card = authCard("Create your account", "Use the single-use invite link an admin shared with you.");
    const form = el("form", "auth-form");

    const invite = textInput("text", "invite", "Invite code", "off");
    invite.input.value = inviteCode || "";
    invite.input.maxLength = 128;

    const username = textInput("text", "username", "Username", "username");
    username.input.maxLength = 32;
    const password = textInput("password", "password", "Password", "new-password");
    password.input.maxLength = 128;
    password.input.minLength = 8;
    const confirm = textInput("password", "confirm", "Confirm password", "new-password");
    confirm.input.maxLength = 128;

    username.input.placeholder = "3-32 letters, digits, dots, dashes or underscores";

    const error = el("p", "form-error hidden");
    const submit = el("button", "primary", "Create account");
    submit.type = "submit";

    form.append(
      field("Invite code", invite.input),
      field("Username", username.input),
      field("Password", password.input),
      field("Confirm password", confirm.input),
      error,
      submit,
    );

    form.addEventListener("submit", async (event) => {
      event.preventDefault();
      setError(error, "");
      if (password.input.value !== confirm.input.value) {
        setError(error, "The passwords do not match.");
        return;
      }
      submit.disabled = true;
      submit.textContent = "Creating…";
      try {
        const result = await api("/api/auth/signup", {
          method: "POST",
          body: JSON.stringify({
            invite: invite.input.value.trim(),
            username: username.input.value.trim(),
            password: password.input.value,
          }),
        });
        enterApp(result.user);
      } catch (err) {
        setError(error, err.message);
      } finally {
        submit.disabled = false;
        submit.textContent = "Create account";
      }
    });

    const hint = el("p", "auth-hint");
    hint.append("Already have an account? ", link("/login", "Sign in"), ".");
    card.append(form, hint);
    ui.authView.replaceChildren(card);
    (inviteCode ? username.input : invite.input).focus();
  }

  // ---- Invites (admin) -----------------------------------------------------

  async function openInvites() {
    if (!ui.invitesDialog.open) ui.invitesDialog.showModal();
    ui.invitesDialog.replaceChildren(el("p", "muted", "Loading invites…"));
    try {
      const data = await api("/api/invites");
      renderInvitesDialog(data.invites || []);
    } catch (err) {
      renderInvitesDialog([], err.message);
    }
  }

  function renderInvitesDialog(invites, loadError) {
    const dialog = ui.invitesDialog;

    const close = el("button", "ghost", "Close");
    close.type = "button";
    close.addEventListener("click", () => dialog.close());

    const header = el("header", "dialog-head");
    header.append(el("h2", null, "Invites"), close);

    const form = el("form", "invite-form");
    form.append(el("p", "muted", "Invites are single-use. Share the link with one person."));

    const select = el("select");
    [
      ["24", "1 day"],
      ["168", "7 days"],
      ["720", "30 days"],
    ].forEach(([value, label]) => {
      const option = el("option", null, label);
      option.value = value;
      select.append(option);
    });
    select.value = "168";

    const createButton = el("button", "primary", "Create invite");
    createButton.type = "submit";
    const createError = el("p", "form-error hidden");
    setError(createError, loadError);
    const result = el("div", "invite-result hidden");

    const list = el("div", "invite-list");
    renderInviteList(list, invites, createError);

    form.append(field("Expires", select), createButton, createError, result);
    form.addEventListener("submit", async (event) => {
      event.preventDefault();
      setError(createError, "");
      result.classList.add("hidden");
      createButton.disabled = true;
      createButton.textContent = "Creating…";
      try {
        const created = await api("/api/invites", {
          method: "POST",
          body: JSON.stringify({ expires_in_hours: Number(select.value) }),
        });
        const url = new URL(created.path, window.location.origin).href;
        result.replaceChildren(
          el("p", "muted", `Link for one person (expires ${formatDate(created.expires_at)}):`),
        );
        const row = el("div", "copy-row");
        const linkInput = el("input", "invite-link");
        linkInput.type = "text";
        linkInput.readOnly = true;
        linkInput.value = url;
        const copy = el("button", "ghost", "Copy");
        copy.type = "button";
        copy.addEventListener("click", async () => {
          try {
            await navigator.clipboard.writeText(url);
            copy.textContent = "Copied";
          } catch {
            linkInput.select();
            document.execCommand("copy");
            copy.textContent = "Copied";
          }
          setTimeout(() => {
            copy.textContent = "Copy";
          }, 1500);
        });
        row.append(linkInput, copy);
        result.append(row);
        result.classList.remove("hidden");

        const refreshed = await api("/api/invites");
        renderInviteList(list, refreshed.invites || [], createError);
      } catch (err) {
        setError(createError, err.message);
      } finally {
        createButton.disabled = false;
        createButton.textContent = "Create invite";
      }
    });

    dialog.replaceChildren(header, form, el("h3", null, "Recent invites"), list);
  }

  function renderInviteList(container, invites, errorNode) {
    container.replaceChildren();
    if (invites.length === 0) {
      container.append(el("p", "muted", "No invites yet."));
      return;
    }

    invites
      .slice()
      .reverse()
      .forEach((invite) => {
        const row = el("div", "invite-row");
        const info = el("div", "invite-info");
        info.append(el("span", `badge ${invite.status}`, invite.status));

        const detail = el("span", "muted");
        if (invite.status === "used") {
          detail.textContent = `created ${formatDate(invite.created_at)} · used by ${invite.used_by}`;
        } else if (invite.status === "expired") {
          detail.textContent = `created ${formatDate(invite.created_at)} · expired ${formatDate(invite.expires_at)}`;
        } else {
          detail.textContent = `created ${formatDate(invite.created_at)} · expires ${formatDate(invite.expires_at)}`;
        }
        info.append(detail);
        row.append(info);

        if (invite.status === "active") {
          const revoke = el("button", "ghost", "Revoke");
          revoke.type = "button";
          revoke.addEventListener("click", async () => {
            if (!window.confirm("Revoke this invite? The link will stop working.")) return;
            revoke.disabled = true;
            try {
              await api("/api/invites/revoke", {
                method: "POST",
                body: JSON.stringify({ id: invite.id }),
              });
              const refreshed = await api("/api/invites");
              renderInviteList(container, refreshed.invites || [], errorNode);
            } catch (err) {
              setError(errorNode, err.message);
              revoke.disabled = false;
            }
          });
          row.append(revoke);
        }

        container.append(row);
      });
  }

  // ---- Chat ----------------------------------------------------------------

  function scrollToEnd() {
    ui.log.scrollTop = ui.log.scrollHeight;
  }

  function addMessage(role, text) {
    const message = el("article", `msg ${role}`);
    message.append(el("div", "bubble", text));
    ui.log.append(message);
    scrollToEnd();
    return message;
  }

  const PREVIEW_ROWS = 10;

  function renderTable(query, preview) {
    const wrap = el("div", "table-wrap");
    const table = el("table");

    const head = el("thead");
    const headRow = el("tr");
    query.columns.forEach((name) => headRow.append(el("th", null, name)));
    head.append(headRow);

    const body = el("tbody");
    query.rows.forEach((row, index) => {
      const tr = el("tr");
      if (preview && index >= preview) tr.className = "extra";
      row.forEach((cell) => {
        tr.append(cell === null ? el("td", "null", "NULL") : el("td", null, cell));
      });
      body.append(tr);
    });

    table.append(head, body);
    wrap.append(table);

    if (preview && query.rows.length > preview) {
      const note = el("p", "note preview-note", `Showing ${preview} of ${query.rows.length} rows`);
      wrap.append(note);
    } else if (query.total_rows > query.rows.length) {
      wrap.append(el("p", "note", `Showing ${query.rows.length} of ${query.total_rows} rows`));
    }
    return wrap;
  }

  function renderQuery(query, open) {
    const details = el("details", "query");
    details.open = open;

    const summary = el(
      "summary",
      null,
      query.error_message ? "Query failed" : `${query.total_rows} row${query.total_rows === 1 ? "" : "s"}`,
    );
    details.append(summary, el("pre", "sql", query.sql));

    if (query.error_message) {
      details.append(el("p", "error-text", query.error_message));
    } else if (query.columns.length > 0) {
      details.append(renderTable(query));
    }
    return details;
  }

  // The reply itself should read like a conversation. The result stays visible, but
  // only the first rows: SQL and the rest of the rows wait behind one quiet expander.
  function renderData(queries) {
    const usable = queries.filter((query) => !query.error_message && query.columns.length > 0);
    if (usable.length === 0) return null;

    const panel = el("div", "chat-data");
    usable.forEach((query) => {
      const lookup = el("div", "lookup");
      const table = renderTable(query, PREVIEW_ROWS);
      lookup.append(table);

      const hidden = query.rows.length - PREVIEW_ROWS;
      const details = el("details", "query-more");
      details.append(
        el("summary", null, hidden > 0 ? `Show SQL and ${hidden} more rows` : "Show SQL"),
        el("pre", "sql", query.sql),
      );
      details.addEventListener("toggle", () => {
        lookup.classList.toggle("expanded", details.open);
        const note = table.querySelector(".preview-note");
        if (!note) return;
        note.textContent = details.open
          ? `Showing ${query.rows.length} of ${query.total_rows} rows`
          : `Showing ${PREVIEW_ROWS} of ${query.rows.length} rows`;
      });
      lookup.append(details);
      panel.append(lookup);
    });
    return panel;
  }

  async function send(text) {
    state.busy = true;
    ui.send.disabled = true;
    addMessage("user", text);
    const pending = addMessage("assistant pending", "Thinking…");

    const isDirectSql = text.startsWith(SQL_PREFIX);
    try {
      const response = await fetch("/api/chat", {
        method: "POST",
        credentials: "same-origin",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          message: text,
          history: isDirectSql ? [] : state.history.slice(-MAX_HISTORY_TURNS),
        }),
      });
      if (response.status === 401) {
        window.location.href = "/login";
        return;
      }
      const data = await response.json().catch(() => ({ error: `HTTP ${response.status}` }));
      pending.remove();
      if (!response.ok) throw new Error(data.error || `HTTP ${response.status}`);

      const reply = addMessage("assistant", data.answer || "");
      if (!data.answer) reply.classList.add("no-text");
      const queries = data.queries || [];
      if (isDirectSql) {
        // A /sql request asked for the query, so its result is the answer.
        queries.forEach((query) => reply.append(renderQuery(query, true)));
      } else {
        const panel = renderData(queries);
        if (panel) reply.append(panel);
      }
      if (!isDirectSql && data.answer) {
        state.history.push({ role: "user", content: text }, { role: "assistant", content: data.answer });
      }
    } catch (error) {
      pending.remove();
      addMessage("assistant error", error.message || String(error));
    } finally {
      state.busy = false;
      ui.send.disabled = false;
      ui.input.focus();
      scrollToEnd();
    }
  }

  function resize() {
    ui.input.style.height = "auto";
    ui.input.style.height = `${Math.min(ui.input.scrollHeight, 180)}px`;
  }

  function buildIntro() {
    const intro = el("section", "intro");
    intro.append(el("p", null, "Conversation cleared. Ask a new question."));
    return intro;
  }

  function wireChat() {
    ui.form.addEventListener("submit", (event) => {
      event.preventDefault();
      const text = ui.input.value.trim();
      if (!text || state.busy) return;
      ui.input.value = "";
      resize();
      send(text);
    });

    ui.input.addEventListener("keydown", (event) => {
      if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
        event.preventDefault();
        ui.form.requestSubmit();
      }
    });
    ui.input.addEventListener("input", resize);

    ui.newChat.addEventListener("click", () => {
      if (state.busy) return;
      state.history = [];
      ui.log.replaceChildren(buildIntro());
      ui.input.focus();
    });

    ui.logoutButton.addEventListener("click", async () => {
      try {
        await api("/api/auth/logout", { method: "POST", body: "{}" });
      } catch {
        // Signing out is best-effort; reloading still clears the local view.
      }
      window.location.href = "/login";
    });

    ui.invitesButton.addEventListener("click", openInvites);

    SUGGESTIONS.forEach((text) => {
      const chip = el("button", "chip", text);
      chip.type = "button";
      chip.addEventListener("click", () => {
        if (state.busy) return;
        send(text);
      });
      ui.suggestions.append(chip);
    });
  }

  // ---- Boot ----------------------------------------------------------------

  async function boot() {
    let me;
    try {
      me = await api("/api/auth/me");
    } catch (err) {
      showLogin(`Could not reach the server: ${err.message}`);
      return;
    }

    state.authEnabled = Boolean(me.auth_enabled);
    if (!state.authEnabled) {
      enterApp(null);
      return;
    }
    if (me.authenticated && me.user) {
      enterApp(me.user);
      return;
    }

    const params = new URLSearchParams(window.location.search);
    const invite = params.get("invite") || "";
    if (window.location.pathname === "/signup" || invite) {
      showSignup(invite);
    } else {
      showLogin();
    }
  }

  boot();
})();
