// The page: the service's state every few seconds, set-up of each part, the rules and the sealed log.
// Everything shown is built with DOM nodes, never HTML strings: rules, chat titles and messages are other people's text.
"use strict";

const SOURCES = { telegram: "Telegram", sms: "SMS", call: "Calls" };
const SENDER_HINT = {
  telegram: "@username, t.me link or chat id",
  sms: "number or sender name; empty for anyone",
  call: "number or contact name; empty for anyone",
};
const $ = (id) => document.getElementById(id);
let status = null;
let chats = null;
let defaultPayload = "";
let logEntries = [];
let logDone = false;
// What each panel last showed: a panel is drawn again only when that changes, so nothing typed into it is
// wiped by the next look at the state.
const shown = {};

function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs)) {
    if (key === "on") for (const [event, fn] of Object.entries(value)) node.addEventListener(event, fn);
    else if (key === "class") node.className = value;
    else if (value === true) node.setAttribute(key, "");
    else if (value !== false && value != null) node.setAttribute(key, value);
  }
  for (const child of children.flat()) if (child != null && child !== false) node.append(child);
  return node;
}

const fill = (box, ...children) => box.replaceChildren(...children.flat().filter((child) => child != null && child !== false));

function changed(panel, value) {
  const now = JSON.stringify(value);
  if (shown[panel] === now) return false;
  shown[panel] = now;
  return true;
}

async function api(method, path, body) {
  const response = await fetch(path, {
    method,
    credentials: "same-origin",
    headers: { "X-Taps": "1", ...(body ? { "Content-Type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (response.status === 401 && path !== "/api/session") {
    showSignIn();
    throw new Error("Sign in first.");
  }
  const data = await response.json().catch(() => ({}));
  if (!response.ok) throw Object.assign(new Error(data.error || response.statusText), { status: response.status });
  return data;
}

function showSignIn() {
  status = null;
  $("app").hidden = true;
  $("sign-out").hidden = $("lock").hidden = $("service-state").hidden = true;
  $("sign-in").hidden = false;
  $("token").focus();
}

function errorLine() { return el("p", { class: "error", hidden: true }); }
function say(node, message) { node.textContent = message || ""; node.hidden = !message; }

// A form whose fields are sent to an action; the action's error is shown under it.
function form(fields, label, action, extra = {}) {
  const error = errorLine();
  const node = el("form", { class: "stack", on: { submit: async (event) => {
    event.preventDefault();
    const values = Object.fromEntries(fields.map((f) => [f.name, f.value]));
    try { await action(values); fields.forEach((f) => { if (f.type === "password") f.value = ""; }); say(error, ""); await refresh(); }
    catch (err) { say(error, err.message); }
  } } }, fields.map((f) => f.labelText ? el("label", {}, f.labelText, f) : f), el("div", { class: "row" },
    el("button", { type: "submit" }, label), extra.more || null), error);
  return node;
}

function input(name, attrs = {}, labelText = null) {
  const node = el("input", { name, autocomplete: "off", ...attrs });
  node.labelText = labelText;
  return node;
}

function head(title, pill, tone = "") {
  return el("div", { class: "tap-head" }, el("h2", {}, title), pill ? el("span", { class: `pill ${tone}` }, pill) : null);
}

// ── the service ────────────────────────────────────────────────────────────

function renderService() {
  const box = $("service");
  const state = status.service.state;
  const pill = $("service-state");
  pill.hidden = false;
  pill.textContent = state === "unlocked" ? "unlocked" : state === "locked" ? "locked" : "new";
  pill.className = `pill ${state === "unlocked" ? "good" : "warn"}`;
  $("lock").hidden = state !== "unlocked";
  if (state === "unlocked") { box.hidden = true; return; }
  box.hidden = false;
  if (state === "new") {
    const first = input("passphrase", { type: "password", placeholder: "Passphrase", required: true, minlength: "8" });
    const second = input("again", { type: "password", placeholder: "Once more", required: true });
    fill(box, head("Welcome"),
      el("p", {}, "Choose a passphrase for this service. It opens the Telegram session and the log of calls and SMS, and it is kept nowhere: after every restart it has to be typed here again. Without it nobody can read either — and nor can you, if you forget it."),
      form([first, second], "Set the passphrase", async (v) => {
        if (v.passphrase !== v.again) throw new Error("The two differ.");
        await api("POST", "/api/setup", { passphrase: v.passphrase });
      }));
  } else {
    fill(box, head("Locked"),
      el("p", { class: "muted" }, "The service has restarted. Telegram waits and the log stays sealed until the passphrase is typed; the phone keeps working and logging meanwhile."),
      form([input("passphrase", { type: "password", placeholder: "Passphrase", required: true })], "Unlock",
        (v) => api("POST", "/api/unlock", { passphrase: v.passphrase })));
  }
}

// ── Telegram ───────────────────────────────────────────────────────────────

function telegramSettings(tap) {
  return form([
    input("api_id", { inputmode: "numeric", placeholder: "1234567", required: true, value: tap.api_id || "" }, "api_id"),
    input("api_hash", { type: "password", placeholder: "32 hexadecimal characters", required: true }, "api_hash"),
  ], "Save", (v) => api("PUT", "/api/telegram", v));
}

function renderTelegram() {
  const box = $("telegram");
  const tap = status.telegram;
  const pills = { unconfigured: ["not set up", ""], locked: ["locked", "warn"], signed_out: ["not signed in", "warn"],
                  stopped: ["stopped", "bad"], starting: ["starting…", ""], asking: ["Telegram asks", "warn"], running: ["forwarding", "good"] };
  const [label, tone] = pills[tap.state] || [tap.state, ""];
  const parts = [head("Telegram", label, tone)];
  if (tap.error) parts.push(el("p", { class: "error" }, tap.error));

  if (tap.state === "unconfigured") {
    parts.push(el("p", { class: "muted" }, "Create an application at ", el("a", { href: "https://my.telegram.org", target: "_blank", rel: "noopener" }, "my.telegram.org"),
      " → API development tools, and give its api_id and api_hash here."), telegramSettings(tap));
  } else if (tap.state === "locked") {
    parts.push(el("p", { class: "muted" }, "Starts when the service is unlocked."));
  } else if (tap.state === "signed_out" || tap.state === "stopped") {
    parts.push(el("p", { class: "muted" }, tap.state === "signed_out"
      ? "Sign the account in: Telegram will ask for its phone number, the code it sends, and the password if it has one. Each answer goes straight to Telegram and is kept nowhere."
      : "The session is here but not running."),
      el("div", { class: "row" },
        el("button", { on: { click: () => act("POST", "/api/telegram/sign-in") } }, tap.state === "signed_out" ? "Sign in to Telegram" : "Start"),
        removeTelegram()));
  } else if (tap.state === "starting") {
    parts.push(el("p", { class: "muted" }, "Starting TDLib…"));
  } else if (tap.state === "asking") {
    const prompt = tap.prompt;
    if (prompt.notes.length) parts.push(el("div", { class: "notes" }, prompt.notes.map((note) => el("span", {}, note))));
    const field = input("value", { type: prompt.secret ? "password" : "text", placeholder: prompt.text, required: true,
                                   inputmode: prompt.text === "Code" ? "numeric" : null }, prompt.text);
    parts.push(form([field], "Send", (v) => api("POST", "/api/telegram/answer", v), {
      more: prompt.resend ? el("button", { type: "button", class: "quiet", on: { click: () => act("POST", "/api/telegram/answer", { value: "" }) } }, "Send the code again") : null,
    }));
  } else if (tap.state === "running") {
    parts.push(el("p", {}, `Signed in as ${tap.account}.`));
    const actions = el("div", { class: "row" },
      el("button", { class: "quiet", on: { click: loadChats } }, chats ? "Refresh chats" : "Chats"),
      el("button", { class: "danger", on: { click: () => confirmIn(actions, "End the session? Signing in again needs a new code.", "Sign out",
        async () => { await api("POST", "/api/telegram/logout"); chats = null; }) } }, "Sign out of Telegram…"));
    parts.push(actions);
    if (chats) parts.push(el("ul", { class: "chats" }, chats.map((chat) => el("li", {},
      el("span", {}, chat.title || "(no title)", " ", el("code", {}, chat.username || String(chat.id))),
      el("button", { class: "link", on: { click: () => useSender("telegram", chat.username || String(chat.id)) } }, "use")))));
  }
  fill(box, parts);
}

function removeTelegram() {
  const holder = el("span");
  holder.append(el("button", { class: "link", on: { click: () => confirmIn(holder, "Forget the application and the session here?", "Remove",
    () => api("DELETE", "/api/telegram")) } }, "Remove…"));
  return holder;
}

function confirmIn(box, question, label, action) {
  box.replaceChildren(el("span", { class: "muted" }, question),
    el("button", { class: "danger", on: { click: async () => { await action(); shown.telegram = shown.phone = shown.link = null; refresh(); } } }, label),
    el("button", { class: "quiet", on: { click: () => { shown.telegram = shown.phone = shown.link = null; refresh(); } } }, "Cancel"));
}

async function act(method, path, body) {
  try { await api(method, path, body); alertIn(""); } catch (err) { alertIn(err.message); }
  shown.telegram = shown.phone = null;
  await refresh();
}

function alertIn(message) { say($("page-error"), message); }

async function loadChats() {
  chats = (await api("GET", "/api/telegram/chats")).chats;
  shown.telegram = null;
  renderTelegram();
}

function useSender(source, sender) {
  $("rule-source").value = source;
  sourceChanged();
  $("rule-sender").value = sender;
  $("rule-words").focus();
}

// ── the phone ──────────────────────────────────────────────────────────────

function renderPhone() {
  const box = $("phone");
  const phone = status.phone;
  const pairing = phone.pairing;
  if (pairing.state === "waiting" || pairing.state === "confirm") {
    const parts = [head("Pairing a phone", `${Math.floor(pairing.seconds_left / 60)}:${String(pairing.seconds_left % 60).padStart(2, "0")}`, "warn")];
    if (!pairing.car_kit) parts.push(el("p", { class: "error" }, "This machine's Bluetooth is not set up as a car kit, so a phone may not offer its messages: run the install script's Bluetooth step."));
    if (pairing.state === "waiting") {
      parts.push(el("ol", { class: "steps" },
        el("li", {}, "On the phone, open Settings → Bluetooth."),
        el("li", {}, "Under other devices, pick ", el("b", {}, pairing.machine || "this machine"), ".")),
        el("p", { class: "muted" }, "The code to compare appears here."));
    } else {
      parts.push(el("p", {}, `${pairing.name || "A phone"} asks to pair. Does it show this code?`),
        el("p", { class: "code" }, pairing.passkey || "—"),
        el("div", { class: "row" },
          el("button", { on: { click: () => act("POST", "/api/phone/pair/confirm", { accept: true }) } }, "Same code — pair"),
          el("button", { class: "danger", on: { click: () => act("POST", "/api/phone/pair/confirm", { accept: false }) } }, "Different")),
        el("p", { class: "muted" }, "Then tap Pair on the phone too."));
    }
    parts.push(el("button", { class: "link", on: { click: () => act("POST", "/api/phone/pair/cancel") } }, "Stop pairing"));
    fill(box, parts);
    return;
  }
  if (!phone.address) {
    fill(box, head("Phone", "none", ""),
      pairing.error ? el("p", { class: "error" }, pairing.error) : null,
      el("p", { class: "muted" }, "Pair a phone that stays here with its own SIM: this machine becomes its car kit, and gets its calls and SMS."),
      el("button", { on: { click: () => act("POST", "/api/phone/pair") } }, "Pair a phone"));
    return;
  }
  const both = phone.calls && phone.messages;
  const pill = phone.reconnecting ? ["reconnecting", "warn"] : both ? ["connected", "good"] : phone.calls || phone.messages ? ["partly connected", "warn"] : ["not connected", "bad"];
  const state = (on) => el("span", { class: `pill ${on ? "good" : "bad"}` }, on ? "connected" : "not connected");
  const actions = el("div", { class: "row" },
    el("button", { disabled: phone.reconnecting, title: "Drops the Bluetooth link to the phone and brings it back", on: { click: () => act("POST", "/api/phone/reconnect") } }, "Reconnect"),
    el("button", { class: "danger", on: { click: () => confirmIn(actions,
      "Disconnect and forget this phone? Pairing another takes its place.", "Disconnect", () => api("DELETE", "/api/phone")) } }, "Disconnect phone…"));
  fill(box,
    head(phone.name || "Phone", pill[0], pill[1]),
    el("ul", { class: "lines" }, el("li", {}, el("span", {}, "Calls"), state(phone.calls)),
      el("li", {}, el("span", {}, "SMS"), state(phone.messages)),
      phone.battery === null ? null : el("li", {}, el("span", {}, "Battery"),
        el("span", { class: `pill ${phone.battery <= 1 ? "bad" : "good"}` }, `${phone.battery} of 5`))),
    phone.error ? el("p", { class: "error" }, phone.error) : null,
    !phone.reconnecting && phone.calls && !phone.messages ? el("p", { class: "muted" }, "No SMS? On the phone: Settings → Bluetooth → ⓘ next to this machine → Show Notifications.") : null,
    !phone.reconnecting && !phone.calls && !phone.messages ? el("p", { class: "muted" }, "Out of reach of this machine, Bluetooth off, or the phone is off: nothing arrives until it is back.") : null,
    el("p", { class: "muted" }, el("code", {}, phone.address)),
    actions);
}

// ── rules ──────────────────────────────────────────────────────────────────

function where(url) {
  try { const u = new URL(url); return u.host + u.pathname; } catch { return url; }
}

function renderRules(rules) {
  const list = $("rules");
  if (!rules.length) {
    list.replaceChildren(el("li", { class: "empty" }, "No rules yet: nothing is posted anywhere."));
    return;
  }
  list.replaceChildren(...rules.map((rule) => {
    const found = (status.senders || {})[rule.id];
    const who = [rule.sender || "anyone"];
    if (found && found.title) who.push(` · ${found.title}`);
    if (found && found.error) who.push(el("span", { class: "error" }, ` · not found: ${found.error}`));
    const what = [];
    if (rule.source === "call") what.push("every call");
    else {
      if (rule.words.length) what.push("containing ", rule.words.map((w) => el("span", { class: "chip" }, w)));
      if (rule.pattern) what.push(" matching ", el("code", {}, rule.pattern));
      if (!rule.words.length && !rule.pattern) what.push("every message");
    }
    const controls = el("div", { class: "confirm" });
    const ask = () => controls.replaceChildren(
      el("button", { class: "danger", on: { click: async () => { await api("DELETE", `/api/rules/${rule.id}`); shown.rules = null; loadRules(); } } }, "Remove"),
      el("button", { class: "quiet", on: { click: rest } }, "Keep"));
    // A pending "Remove?" must not be redrawn away by the next look at the rules.
    const rest = () => controls.replaceChildren(el("button", { class: "link", on: { click: ask } }, "Remove…"));
    rest();
    return el("li", { class: "rule" },
      el("span", { class: "source" }, SOURCES[rule.source] || rule.source),
      el("div", { class: "rule-body" },
        el("span", { class: "who" }, ...who),
        el("span", { class: "what" }, ...what),
        el("span", { class: "to-line" }, "→ ", el("code", { title: rule.deliver.url }, where(rule.deliver.url)),
          rule.deliver.token ? el("span", { class: "chip" }, "token") : null,
          ` · since ${new Date(rule.created_at).toLocaleString()}`)),
      controls);
  }));
}

async function loadRules() {
  try {
    const data = await api("GET", "/api/rules");
    defaultPayload = data.default_payload;
    if (!$("rule-payload").value) $("rule-payload").value = remembered("payload") || defaultPayload;
    if (!$("rule-url").value) $("rule-url").value = remembered("url") || "";
    if (changed("rules", [data.rules, status.senders])) renderRules(data.rules);
  } catch (err) { $("rules").replaceChildren(el("li", { class: "error" }, err.message)); }
}

function remembered(key) { try { return localStorage.getItem(`taps.${key}`) || ""; } catch { return ""; } }
function remember(key, value) { try { localStorage.setItem(`taps.${key}`, value); } catch { /* private window */ } }

function sourceChanged() {
  const source = $("rule-source").value;
  $("rule-sender").placeholder = SENDER_HINT[source];
  $("rule-sender").required = source === "telegram";
  $("rule-words-label").hidden = $("rule-pattern-label").hidden = source === "call";
}

function renderSources() {
  const select = $("rule-source");
  if (!select.options.length) {
    select.replaceChildren(...Object.keys(SOURCES).map((s) => el("option", { value: s }, SOURCES[s])));
    sourceChanged();
  }
}

async function addRule(event) {
  event.preventDefault();
  const source = $("rule-source").value;
  const spec = {
    source,
    sender: $("rule-sender").value,
    words: source === "call" ? [] : $("rule-words").value.split(",").map((w) => w.trim()).filter(Boolean),
    pattern: source === "call" ? "" : $("rule-pattern").value,
    deliver: { url: $("rule-url").value, payload: $("rule-payload").value, token: $("rule-token").value },
  };
  try {
    await api("POST", "/api/rules", spec);
    remember("url", spec.deliver.url);
    remember("payload", spec.deliver.payload);
    say($("rule-error"), "");
    for (const id of ["rule-sender", "rule-words", "rule-pattern", "rule-token"]) $(id).value = "";
    shown.rules = null;
    await loadRules();
  } catch (err) { say($("rule-error"), err.message); }
}

// ── the log ────────────────────────────────────────────────────────────────

async function loadLog(more = false) {
  if (status.service.state !== "unlocked") {
    logEntries = []; logDone = false;
    fill($("log"), el("p", { class: "muted" }, "Sealed: unlock the service to read it."));
    return;
  }
  try {
    const page = (await api("GET", `/api/log?limit=50&skip=${more ? logEntries.length : 0}`)).entries;
    logEntries = more ? logEntries.concat(page) : page;
    logDone = page.length < 50;
  } catch (err) { fill($("log"), el("p", { class: "error" }, err.message)); return; }
  if (changed("log", [logEntries, logDone])) renderLog();
}

function renderLog() {
  if (!logEntries.length) { fill($("log"), el("p", { class: "muted" }, "Nothing yet.")); return; }
  fill($("log"), el("ul", { class: "log" }, logEntries.map((entry) => {
    const who = entry.kind === "call" ? (entry.number || "hidden number") : (entry.sender || "?");
    return el("li", { class: entry.kind },
      el("span", { class: "when" }, new Date(entry.at * 1000).toLocaleString()),
      el("span", { class: "kind" }, entry.kind === "call" ? "Call" : "SMS"),
      el("span", { class: "from" }, who, entry.name ? el("span", { class: "muted" }, ` · ${entry.name}`) : null),
      entry.kind === "sms" ? el("span", { class: "text" }, entry.text || "") : el("span", { class: "text muted" }, entry.note || "rang"),
      entry.forwarded && entry.forwarded.length ? el("span", { class: "fwd" }, "→ ", entry.forwarded.map((id) => el("span", { class: "chip" }, id))) : null);
  })), logDone ? null : el("button", { class: "quiet", on: { click: () => loadLog(true) } }, "Older"));
}

// ── lately, and the link to a controller ───────────────────────────────────

function renderActivity() {
  const entries = status.activity || [];
  const outcome = { done: "posted", retry: "will retry", drop: "refused" };
  $("activity").replaceChildren(...(entries.length ? entries.map((entry) => el("li", {},
    el("span", {}, new Date(entry.at * 1000).toLocaleTimeString()),
    el("span", { class: "src" }, SOURCES[entry.source] || entry.source),
    el("span", {}, entry.sender || "—"),
    el("span", { class: entry.outcome === "done" ? "" : "error" }, outcome[entry.outcome] || entry.outcome)))
    : [el("li", { class: "empty" }, "Nothing yet.")]));
}

function renderLink() {
  const box = $("link");
  const link = status.link;
  if (!link) {
    fill(box, head("Controller", "none"),
      el("p", { class: "muted" }, "Optional: a server that manages this service from elsewhere. It gives an address and a token, and this service connects to it — nothing has to reach this machine from outside."),
      form([input("url", { placeholder: "wss://controller.example.org/api/taps/link", required: true }, "Link address"),
            input("token", { type: "password", required: true }, "Token")], "Connect", (v) => api("PUT", "/api/link", v)));
    return;
  }
  const actions = el("div", { class: "row" }, el("button", { class: "danger", on: { click: () => confirmIn(actions,
    "Disconnect from the controller?", "Disconnect", () => api("DELETE", "/api/link")) } }, "Disconnect…"));
  fill(box, head("Controller", link.connected ? "connected" : "not connected", link.connected ? "good" : "bad"),
    el("p", {}, el("code", {}, link.url)), link.error && !link.connected ? el("p", { class: "error" }, link.error) : null, actions);
}

// ── the whole page ─────────────────────────────────────────────────────────

async function refresh() {
  try { status = await api("GET", "/api/status"); }
  catch { return; }
  $("sign-in").hidden = true;
  $("app").hidden = false;
  $("sign-out").hidden = false;
  if (changed("service", status.service)) renderService();
  if (logEntries.length <= 50) loadLog();  // new calls and SMS show up; an older page being read stays
  loadRules();  // rules made elsewhere (through the API, or a controller) show up too
  if (changed("telegram", status.telegram)) renderTelegram();
  if (changed("phone", status.phone)) renderPhone();
  if (changed("activity", status.activity)) renderActivity();
  if (changed("link", status.link)) renderLink();
}

async function start() {
  await refresh();
  if (!status) return;
  renderSources();
  await loadRules();
}

$("sign-in-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  try {
    await api("POST", "/api/session", { token: $("token").value });
    $("token").value = "";
    say($("sign-in-error"), "");
    for (const key of Object.keys(shown)) delete shown[key];
    await start();
  } catch (err) { say($("sign-in-error"), err.message); }
});
$("sign-out").addEventListener("click", async () => { await api("DELETE", "/api/session"); showSignIn(); });
$("lock").addEventListener("click", async () => { await api("POST", "/api/lock"); await refresh(); });
$("rule-source").addEventListener("change", sourceChanged);
$("rule-form").addEventListener("submit", addRule);
setInterval(() => { if (status && !document.hidden) refresh(); }, 3000);
start();
