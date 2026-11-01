(() => {
  "use strict";

  const MAX_HISTORY_TURNS = 10;
  const SQL_PREFIX = "/sql ";

  const SUGGESTIONS = [
    "Who are the top players on the leaderboard?",
    "Which heroes win the most games?",
    "How many players are on the leaderboard?",
  ];
  const log = document.getElementById("log");
  const form = document.getElementById("composer");
  const input = document.getElementById("input");
  const sendButton = document.getElementById("send");
  const suggestions = document.getElementById("suggestions");
  const newChatButton = document.getElementById("new-chat");

  // Only plain user/assistant text goes back to the server. Query results stay in the UI.
  let history = [];
  let busy = false;

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function scrollToEnd() {
    log.scrollTop = log.scrollHeight;
  }

  function addMessage(role, text) {
    const message = el("article", `msg ${role}`);
    message.append(el("div", "bubble", text));
    log.append(message);
    scrollToEnd();
    return message;
  }

  function renderTable(query) {
    const wrap = el("div", "table-wrap");
    const table = el("table");

    const head = el("thead");
    const headRow = el("tr");
    query.columns.forEach((name) => headRow.append(el("th", null, name)));
    head.append(headRow);

    const body = el("tbody");
    query.rows.forEach((row) => {
      const tr = el("tr");
      row.forEach((cell) => {
        tr.append(cell === null ? el("td", "null", "NULL") : el("td", null, cell));
      });
      body.append(tr);
    });

    table.append(head, body);
    wrap.append(table);
    if (query.total_rows > query.rows.length) {
      wrap.append(el("p", "note", `Showing ${query.rows.length} of ${query.total_rows} rows`));
    }
    return wrap;
  }

  function renderQuery(query) {
    const details = el("details", "query");
    details.open = !query.error_message;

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

  async function send(text) {
    busy = true;
    sendButton.disabled = true;
    addMessage("user", text);
    const pending = addMessage("assistant pending", "Thinking…");

    const isDirectSql = text.startsWith(SQL_PREFIX);
    try {
      const response = await fetch("/api/chat", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ message: text, history: isDirectSql ? [] : history.slice(-MAX_HISTORY_TURNS) }),
      });
      const data = await response.json().catch(() => ({ error: `HTTP ${response.status}` }));
      pending.remove();
      if (!response.ok) throw new Error(data.error || `HTTP ${response.status}`);

      const reply = addMessage("assistant", data.answer || "");
      if (!data.answer) reply.classList.add("no-text");
      (data.queries || []).forEach((query) => reply.append(renderQuery(query)));
      if (!isDirectSql && data.answer) {
        history.push({ role: "user", content: text }, { role: "assistant", content: data.answer });
      }
    } catch (error) {
      pending.remove();
      addMessage("assistant error", error.message || String(error));
    } finally {
      busy = false;
      sendButton.disabled = false;
      input.focus();
      scrollToEnd();
    }
  }

  function resize() {
    input.style.height = "auto";
    input.style.height = `${Math.min(input.scrollHeight, 180)}px`;
  }

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    const text = input.value.trim();
    if (!text || busy) return;
    input.value = "";
    resize();
    send(text);
  });

  input.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
      event.preventDefault();
      form.requestSubmit();
    }
  });
  input.addEventListener("input", resize);

  newChatButton.addEventListener("click", () => {
    if (busy) return;
    history = [];
    log.replaceChildren(buildIntro());
    input.focus();
  });

  function buildIntro() {
    const intro = el("section", "intro");
    intro.append(el("p", null, "Conversation cleared. Ask a new question."));
    return intro;
  }

  SUGGESTIONS.forEach((text) => {
    const chip = el("button", "chip", text);
    chip.type = "button";
    chip.addEventListener("click", () => {
      if (busy) return;
      send(text);
    });
    suggestions.append(chip);
  });

  input.focus();
})();
